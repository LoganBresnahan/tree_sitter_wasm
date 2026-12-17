//! A tree-sitter NIF (geex's ADR-0021 §7, ADR-0023 point 8 and ADR-0059).
//!
//! A portable grammar `.wasm` (wasi-sdk) is loaded into the native tree-sitter runtime (embedded
//! wasmtime) via `WasmStore::load_language`. A text is parsed into a tree, which is kept and never
//! changed, and the grammar's `highlights.scm` is asked about the bytes the caller shows, giving
//! capture spans `{byte_start, byte_end, capture}`.
//!
//! - `grammar.rs`: a compiled grammar, the expensive step, done once (a `ResourceArc`);
//! - `parse.rs`: a text's tree, from nothing or from the last version's;
//! - `query.rs`: the spans and matches over some bytes of it;
//! - `locals.rs`: which names in it are local, from the grammar's `locals.scm` (geex's ADR-0061);
//! - `aside.rs`: a thread for what takes long, with a stack for a text nested as deep as it can be.
//!
//! No call keeps one of the VM's schedulers for long. A small parse or query is done there and
//! then, if that takes less than a millisecond. The rest is done on a thread of its own: the call
//! gives `started`, and the thread sends the caller the answer (`TreeSitterWasm` waits for it).
//! Every parse and every query has a limit; a parse's begins when it has the grammar's parser.

mod aside;
mod grammar;
mod locals;
mod parse;
mod query;

use std::ops::ControlFlow;
use std::time::{Duration, Instant};

use rustler::{Binary, Encoder, Env, Reference, ResourceArc, Term};

use aside::{Answer, Held};
use grammar::Grammar;
use parse::Parsed;
use query::{Found, Patterns};

mod atoms {
    rustler::atoms! { ok, error, timeout, busy, system_limit, started, definition }
}

/// When to give up, if ever.
#[derive(Clone, Copy)]
pub struct Until(Option<Instant>);

impl Until {
    pub fn after(limit: Duration) -> Self {
        Until(Instant::now().checked_add(limit))
    }

    fn passed(&self) -> bool {
        self.0.is_some_and(|at| Instant::now() >= at)
    }

    /// How long there is still to wait, or `None` when there is no more.
    fn left(&self) -> Option<Duration> {
        match self.0 {
            None => Some(Duration::MAX),
            Some(at) => at
                .checked_duration_since(Instant::now())
                .filter(|left| !left.is_zero()),
        }
    }

    /// What to tell tree-sitter when it asks.
    fn go_on(&self) -> ControlFlow<()> {
        if self.passed() {
            ControlFlow::Break(())
        } else {
            ControlFlow::Continue(())
        }
    }
}

pub enum Failed {
    Timeout,
    /// The grammar's parser didn't come free in time.
    Busy,
    /// The system has no thread to give.
    Limit,
    Said(String),
}

impl From<String> for Failed {
    fn from(message: String) -> Self {
        Failed::Said(message)
    }
}

impl Encoder for Failed {
    fn encode<'a>(&self, env: Env<'a>) -> Term<'a> {
        match self {
            Failed::Timeout => (atoms::error(), atoms::timeout()).encode(env),
            Failed::Busy => (atoms::error(), atoms::busy()).encode(env),
            Failed::Limit => (atoms::error(), atoms::system_limit()).encode(env),
            Failed::Said(message) => (atoms::error(), message).encode(env),
        }
    }
}

fn answer<'a>(env: Env<'a>, result: Result<impl Encoder, Failed>) -> Term<'a> {
    match result {
        Ok(value) => (atoms::ok(), value).encode(env),
        Err(failed) => failed.encode(env),
    }
}

/// What a normal scheduler is given, and how many bytes are few enough to try there: a parse takes
/// 100 to 300 ns a byte, a query about 60.
const QUICK: Duration = Duration::from_millis(1);
const FEW_PARSED: usize = 2_048;
const FEW_ASKED: usize = 16_384;

/// Do `what` here with the limits `few`, if there is little enough of it for that, and what doesn't
/// get done so on a thread with the limits that `all` gives then, if there is any time left, and a
/// stack of `size` bytes and a little more.
fn within<'a, Limits: Send + 'static>(
    env: Env<'a>,
    reference: Reference<'a>,
    few: Option<Limits>,
    all: impl FnOnce() -> Option<Limits>,
    size: usize,
    what: impl for<'b> Fn(Env<'b>, Limits) -> Answer<'b> + Send + 'static,
) -> Term<'a> {
    if let Some(few) = few {
        let start = Instant::now();
        let done = aside::caught(|| what(env, few));

        // Tell the scheduler how much of a time slice (a millisecond) that took, so the caller's
        // process gives way as it would have for as much Elixir.
        let percent = (start.elapsed().as_micros() / 10).clamp(1, 100) as i32;
        rustler::schedule::consume_timeslice(env, percent);

        if !matches!(done, Err(Failed::Timeout | Failed::Busy)) {
            return answer(env, done);
        }
    }

    // Out of time: a thread would only say so later.
    let Some(all) = all() else {
        return Failed::Timeout.encode(env);
    };
    aside::start(env, reference, size, move |env| what(env, all))
}

/// `cache_dir` (an absolute path, or `""` for none) keeps compiled grammars on disk, so a later
/// load of the same `.wasm` skips compiling it. `locals` is the grammar's `locals.scm`, if any.
#[rustler::nif(name = "load_grammar_nif")]
fn load_grammar<'a>(
    env: Env<'a>,
    reference: Reference<'a>,
    grammar: Binary<'a>,
    name: String,
    (scm, locals): (String, Option<String>),
    cache_dir: String,
) -> Term<'a> {
    let wasm = Held::new(grammar);
    let size = (scm.len() + locals.as_ref().map_or(0, String::len)) * aside::QUERY;
    aside::start(env, reference, size, move |env| {
        let locals = locals.as_deref();
        let grammar = wasm.read(|wasm| grammar::build(wasm, &name, &scm, locals, &cache_dir))?;
        Ok(ResourceArc::new(grammar).encode(env))
    })
}

#[rustler::nif(name = "load_query_nif")]
fn load_query<'a>(
    env: Env<'a>,
    reference: Reference<'a>,
    grammar: ResourceArc<Grammar>,
    scm: String,
) -> Term<'a> {
    aside::start(env, reference, scm.len() * aside::QUERY, move |env| {
        let query = grammar::query(&grammar.language, &scm)?;
        Ok(ResourceArc::new(Patterns { query, grammar }).encode(env))
    })
}

type Ranges = Option<Vec<(usize, usize)>>;

#[rustler::nif(name = "parse_nif")]
fn parse<'a>(
    env: Env<'a>,
    reference: Reference<'a>,
    grammar: ResourceArc<Grammar>,
    source: Binary<'a>,
    after: Option<ResourceArc<Parsed>>,
    ranges: Ranges,
    (limit_ms, wait_ms, locals): (u64, Option<u64>, bool),
) -> Term<'a> {
    // No time at all isn't worth waiting for.
    if limit_ms == 0 {
        return Failed::Timeout.encode(env);
    }
    let limit = Duration::from_millis(limit_ms);
    let wait = wait_ms.map_or(Duration::MAX, Duration::from_millis);
    // The earlier text counts too: what is gone from it is taken out of its tree node by node.
    let before = after.as_ref().map_or(0, |old| old.source.len());
    let few = source.len().max(before) <= FEW_PARSED;
    // Here it doesn't wait for the parser.
    let few = few.then(|| (Until::after(Duration::ZERO), QUICK.min(limit)));
    let turn = Until::after(wait);
    let all = || Some((turn, limit));
    let size = source.len() * aside::TEXT;
    let source = Held::new(source);

    within(env, reference, few, all, size, move |env, (turn, limit)| {
        let (after, ranges) = (after.as_deref(), ranges.as_deref());
        let parsed = source
            .read(|source| parse::parse(&grammar, source, after, ranges, (turn, limit), locals))?;
        Ok(ResourceArc::new(parsed).encode(env))
    })
}

/// How long a query about `ranges` has: here, if it is about few enough bytes, and on a thread.
fn limits(parsed: &Parsed, ranges: &Ranges, limit_ms: u64) -> (Option<Until>, Until) {
    let asked: usize = match ranges {
        None => parsed.source.len(),
        Some(ranges) => ranges
            .iter()
            .map(|(from, to)| to.saturating_sub(*from))
            .sum(),
    };
    let limit = Duration::from_millis(limit_ms);
    let few = (asked <= FEW_ASKED).then(|| Until::after(QUICK.min(limit)));
    (few, Until::after(limit))
}

#[rustler::nif(name = "spans_nif")]
fn spans<'a>(
    env: Env<'a>,
    reference: Reference<'a>,
    parsed: ResourceArc<Parsed>,
    ranges: Ranges,
    limit_ms: u64,
) -> Term<'a> {
    let (few, all) = limits(&parsed, &ranges, limit_ms);
    let all = || all.left().map(|_| all);
    within(env, reference, few, all, 0, move |env, until| {
        let found = query::captures(&parsed, ranges.as_deref(), until)?;
        let names = names(env, &parsed.grammar.query);
        Ok(named(env, &names, &found).encode(env))
    })
}

#[rustler::nif(name = "matches_nif")]
fn matches<'a>(
    env: Env<'a>,
    reference: Reference<'a>,
    parsed: ResourceArc<Parsed>,
    patterns: ResourceArc<Patterns>,
    ranges: Ranges,
    limit_ms: u64,
) -> Term<'a> {
    if !parse::same(&parsed.grammar, &patterns.grammar) {
        return Failed::Said("query: it is for another grammar than the tree's".into()).encode(env);
    }

    let (few, all) = limits(&parsed, &ranges, limit_ms);
    let all = || all.left().map(|_| all);
    within(env, reference, few, all, 0, move |env, until| {
        let found = query::matches(&parsed, &patterns.query, ranges.as_deref(), until)?;
        let names = names(env, &patterns.query);
        let each = found.iter().map(|one| named(env, &names, one));
        Ok(each.collect::<Vec<_>>().encode(env))
    })
}

/// A query's capture names as terms, made once for a call: every span of one name shares it.
fn names<'a>(env: Env<'a>, query: &tree_sitter::Query) -> Vec<Term<'a>> {
    query
        .capture_names()
        .iter()
        .map(|name| name.encode(env))
        .collect()
}

fn named<'a>(env: Env<'a>, names: &[Term<'a>], found: &[Found]) -> Vec<Term<'a>> {
    found
        .iter()
        .map(|&(from, to, name)| (from, to, names[name as usize]).encode(env))
        .collect()
}

#[rustler::nif]
fn work(parsed: ResourceArc<Parsed>) -> usize {
    parsed.work
}

#[rustler::nif]
fn query_work(parsed: ResourceArc<Parsed>) -> usize {
    parsed.queried.load(std::sync::atomic::Ordering::Relaxed)
}

/// A tree's locals over `ranges` (the whole text for `None`), in the order they start:
/// `{from, to, :definition}`, or `{from, to, {def_from, def_to}}` for a reference that resolved.
/// `nil` for a tree whose grammar has no locals. Only a table already worked out is read: no
/// query, no clock.
#[rustler::nif(name = "locals_nif")]
fn locals<'a>(env: Env<'a>, parsed: ResourceArc<Parsed>, ranges: Ranges) -> Term<'a> {
    let Some(table) = &parsed.locals else {
        return rustler::types::atom::nil().encode(env);
    };
    let over = |entry: &locals::Entry| match &ranges {
        None => true,
        Some(ranges) => ranges
            .iter()
            .any(|&(from, to)| entry.start < to && entry.end > from),
    };
    let each = table
        .entries
        .iter()
        .filter(|entry| over(entry))
        .map(|entry| {
            let what = match entry.local {
                locals::Local::Definition => atoms::definition().encode(env),
                locals::Local::Reference(place) => {
                    let definition = &table.entries[place];
                    (definition.start, definition.end).encode(env)
                }
            };
            (entry.start, entry.end, what).encode(env)
        });
    each.collect::<Vec<_>>().encode(env)
}

/// How many definitions `spans` has looked up in this tree so far: each once in its life.
#[rustler::nif]
fn looked_up(parsed: ResourceArc<Parsed>) -> usize {
    parsed
        .known
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .len()
}

#[rustler::nif(name = "error_nif")]
fn error(parsed: ResourceArc<Parsed>) -> bool {
    parsed.tree().root_node().has_error()
}

fn load(_env: Env, _info: Term) -> bool {
    aside::keep_panics();
    true
}

rustler::init!("Elixir.TreeSitterWasm", load = load);
