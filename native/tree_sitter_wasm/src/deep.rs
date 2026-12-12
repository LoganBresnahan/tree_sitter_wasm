//! Work whose depth is up to its input.
//!
//! tree-sitter calls itself once for each level of a text that it read in more ways than one, when
//! it lets go of them (`stack_node_release`), and once for each level of a query. A dirty
//! scheduler has a stack of 320 KB, and running out of it ends the VM: 12 KB of `a=>a=>a=>` in an
//! Erlang file did. So a parse that isn't small, and the making of any query, is done on a thread
//! of its own, with a stack for the deepest its input could go.

use std::{panic, thread};

use crate::Failed;

/// The stack for a byte of a text, where a level takes 112 bytes and starts with a byte or more.
pub const TEXT: usize = 128;

/// The same for a query, where a level takes up to 320.
pub const QUERY: usize = 512;

/// What any of it has besides. Only what is used of a stack takes memory.
const LEAST: usize = 2 << 20;

/// What none of it is given more than, since a system can refuse a stack bigger than its memory.
/// It is four million levels of a text, and to read those takes 2 KB and more for each.
const MOST: usize = 512 << 20;

/// Do `work` with a stack of `size` bytes and a little more.
pub fn run<T: Send>(size: usize, work: impl FnOnce() -> T + Send) -> Result<T, Failed> {
    thread::scope(|scope| {
        thread::Builder::new()
            .stack_size(LEAST + size.min(MOST))
            .spawn_scoped(scope, work)
            .map_err(|e| Failed::Said(format!("no thread with a stack for it: {e}")))?
            .join()
            .or_else(|panicked| panic::resume_unwind(panicked))
    })
}
