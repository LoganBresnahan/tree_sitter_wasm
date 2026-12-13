//! Work done on a thread of its own, which sends the caller the answer.
//!
//! The VM has one dirty scheduler for each core, and work of its own for them, such as collecting a
//! big heap. A call that held one for as long as it ran, or as long as it waited for a grammar's
//! parser, kept that work and every other call waiting too, however little those had to do. The
//! system's threads all get their turn.
//!
//! And a thread can have the stack that its input needs. tree-sitter calls itself once for each
//! level of a text that it read in more ways than one, when it lets go of them
//! (`stack_node_release`), and once for each level of a query. A dirty scheduler has a stack of
//! 320 KB, and running out of it ends the VM: 12 KB of `a=>a=>a=>` in an Erlang file did.

use std::cell::RefCell;
use std::panic::{self, AssertUnwindSafe};
use std::thread;

use rustler::env::SavedTerm;
use rustler::{Binary, Encoder, Env, OwnedEnv, Reference, Term};

use crate::{answer, atoms, Failed};

/// The stack for a byte of a text, where a level takes 112 bytes and starts with a byte or more.
pub const TEXT: usize = 128;

/// The same for a query, where a level takes up to 320.
pub const QUERY: usize = 512;

/// What any of it has besides. Only what is used of a stack takes memory.
const LEAST: usize = 2 << 20;

/// What none of it is given more than, since a system can refuse a stack bigger than its memory.
/// It is four million levels of a text, and to read those takes 2 KB and more for each.
const MOST: usize = 512 << 20;

pub type Answer<'a> = Result<Term<'a>, Failed>;

/// Start `work` on a thread with a stack of `size` bytes and a little more, and answer `started`.
/// What it gives is sent to the caller as `{reference, answer}`.
pub fn start<'a>(
    env: Env<'a>,
    reference: Reference<'a>,
    size: usize,
    work: impl for<'b> FnOnce(Env<'b>) -> Answer<'b> + Send + 'static,
) -> Term<'a> {
    let caller = env.pid();
    let mut message = OwnedEnv::new();
    let reference = message.save(reference);

    let started = thread::Builder::new()
        .name("tree_sitter".into())
        .stack_size(LEAST + size.min(MOST))
        .spawn(move || {
            // It is no error that the caller has ended since.
            let _ = message.send_and_clear(&caller, |env| {
                (reference.load(env), answer(env, caught(|| work(env))))
            });
        });

    match started {
        Ok(_) => atoms::started().encode(env),
        Err(_) => Failed::Limit.encode(env),
    }
}

thread_local! {
    /// What the last panic on this thread said, and where it was.
    static PANICKED: RefCell<String> = const { RefCell::new(String::new()) };
}

/// Have a panic keep what it says for `caught`. It would print it, and an editor may have the
/// terminal.
pub fn keep_panics() {
    panic::set_hook(Box::new(|panicked| {
        PANICKED.with(|kept| kept.replace(panicked.to_string()));
    }));
}

/// What `work` gives; if it panics, an error as any other is.
pub fn caught<'a>(work: impl FnOnce() -> Answer<'a>) -> Answer<'a> {
    panic::catch_unwind(AssertUnwindSafe(work))
        .unwrap_or_else(|_| Err(Failed::Said(PANICKED.with(|kept| kept.take()))))
}

/// A binary of the caller's that any thread can read. It isn't copied (a short one is).
pub struct Held {
    env: OwnedEnv,
    term: SavedTerm,
}

impl Held {
    pub fn new(binary: Binary) -> Self {
        let env = OwnedEnv::new();
        let term = env.save(binary);
        Held { env, term }
    }

    pub fn read<T>(&self, read: impl FnOnce(&[u8]) -> T) -> T {
        self.env.run(|env| {
            let binary: Binary = self.term.load(env).decode().expect("a binary was kept");
            read(binary.as_slice())
        })
    }
}
