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
//! - `deep.rs`: a stack for a text nested as deep as it can be.
//!
//! Every parse and every query has a deadline. Each is there twice, tried in turn
//! (`TreeSitterWasm`): on a normal scheduler, which answers what is done within a millisecond and
//! says the rest timed out, and then on a dirty one, with the caller's own deadline.

mod deep;
mod grammar;
mod parse;
mod query;

use std::ops::ControlFlow;
use std::time::{Duration, Instant};

use rustler::{Binary, Encoder, Env, ResourceArc, Term};

use grammar::Grammar;
use parse::Parsed;
use query::{Found, Patterns};

mod atoms {
    rustler::atoms! { ok, error, timeout }
}

/// When to give up, if ever.
#[derive(Clone, Copy)]
pub struct Until(Option<Instant>);

impl Until {
    fn after(limit: Duration) -> Self {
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
    Said(String),
}

impl Encoder for Failed {
    fn encode<'a>(&self, env: Env<'a>) -> Term<'a> {
        match self {
            Failed::Timeout => (atoms::error(), atoms::timeout()).encode(env),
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

/// `cache_dir` (an absolute path, or `""` for none) keeps compiled grammars on disk, so a later
/// load of the same `.wasm` skips compiling it.
#[rustler::nif(schedule = "DirtyCpu", name = "load_grammar_nif")]
fn load_grammar<'a>(
    env: Env<'a>,
    grammar: Binary<'a>,
    name: String,
    scm: String,
    cache_dir: String,
) -> Term<'a> {
    let wasm = grammar.as_slice();
    let grammar = deep::run(scm.len() * deep::QUERY, || {
        grammar::build(wasm, &name, &scm, &cache_dir)
    });
    answer(env, said(grammar).map(ResourceArc::new))
}

#[rustler::nif(schedule = "DirtyCpu", name = "load_query_nif")]
fn load_query(env: Env<'_>, grammar: ResourceArc<Grammar>, scm: String) -> Term<'_> {
    let language = &grammar.language;
    let query = deep::run(scm.len() * deep::QUERY, || grammar::query(language, &scm));
    let patterns = said(query).map(|query| Patterns { query, grammar });
    answer(env, patterns.map(ResourceArc::new))
}

fn said<T>(made: Result<Result<T, String>, Failed>) -> Result<T, Failed> {
    made?.map_err(Failed::Said)
}

type Ranges = Option<Vec<(usize, usize)>>;

fn parse<'a>(
    env: Env<'a>,
    grammar: ResourceArc<Grammar>,
    source: Binary<'a>,
    after: Option<ResourceArc<Parsed>>,
    ranges: Ranges,
    small: bool,
    until: Until,
) -> Term<'a> {
    let (after, ranges) = (after.as_deref(), ranges.as_deref());
    let parsed = parse::parse(&grammar, source.as_slice(), after, ranges, small, until);
    answer(env, parsed.map(ResourceArc::new))
}

#[rustler::nif(name = "parse_quick")]
fn parse_quick<'a>(
    env: Env<'a>,
    grammar: ResourceArc<Grammar>,
    source: Binary<'a>,
    after: Option<ResourceArc<Parsed>>,
    ranges: Ranges,
    limit_ms: u64,
) -> Term<'a> {
    // The earlier text counts too: what is gone from it is taken out of its tree node by node.
    let before = after.as_ref().map_or(0, |old| old.source.len());
    let few = source.len().max(before) <= FEW_PARSED;
    quickly(env, few, limit_ms, |until| {
        parse(env, grammar, source, after, ranges, true, until)
    })
}

#[rustler::nif(schedule = "DirtyCpu", name = "parse_dirty")]
fn parse_dirty<'a>(
    env: Env<'a>,
    grammar: ResourceArc<Grammar>,
    source: Binary<'a>,
    after: Option<ResourceArc<Parsed>>,
    ranges: Ranges,
    limit_ms: u64,
) -> Term<'a> {
    parse(env, grammar, source, after, ranges, false, limit(limit_ms))
}

fn spans(env: Env<'_>, parsed: ResourceArc<Parsed>, ranges: Ranges, until: Until) -> Term<'_> {
    let found = query::captures(&parsed, ranges.as_deref(), until);
    let names = names(env, &parsed.grammar.query);
    answer(env, found.map(|found| named(env, &names, &found)))
}

#[rustler::nif(name = "spans_quick")]
fn spans_quick(
    env: Env<'_>,
    parsed: ResourceArc<Parsed>,
    ranges: Ranges,
    limit_ms: u64,
) -> Term<'_> {
    let few = asked(&parsed, &ranges) <= FEW_ASKED;
    quickly(env, few, limit_ms, |until| {
        spans(env, parsed, ranges, until)
    })
}

#[rustler::nif(schedule = "DirtyCpu", name = "spans_dirty")]
fn spans_dirty(
    env: Env<'_>,
    parsed: ResourceArc<Parsed>,
    ranges: Ranges,
    limit_ms: u64,
) -> Term<'_> {
    spans(env, parsed, ranges, limit(limit_ms))
}

fn matches(
    env: Env<'_>,
    parsed: ResourceArc<Parsed>,
    patterns: ResourceArc<Patterns>,
    ranges: Ranges,
    until: Until,
) -> Term<'_> {
    if !parse::same(&parsed.grammar, &patterns.grammar) {
        return Failed::Said("query: it is for another grammar than the tree's".into()).encode(env);
    }

    let found = query::matches(&parsed, &patterns.query, ranges.as_deref(), until);
    let names = names(env, &patterns.query);
    let each = |one: &Vec<Found>| named(env, &names, one);
    answer(
        env,
        found.map(|found| found.iter().map(each).collect::<Vec<_>>()),
    )
}

#[rustler::nif(name = "matches_quick")]
fn matches_quick(
    env: Env<'_>,
    parsed: ResourceArc<Parsed>,
    patterns: ResourceArc<Patterns>,
    ranges: Ranges,
    limit_ms: u64,
) -> Term<'_> {
    let few = asked(&parsed, &ranges) <= FEW_ASKED;
    quickly(env, few, limit_ms, |until| {
        matches(env, parsed, patterns, ranges, until)
    })
}

#[rustler::nif(schedule = "DirtyCpu", name = "matches_dirty")]
fn matches_dirty(
    env: Env<'_>,
    parsed: ResourceArc<Parsed>,
    patterns: ResourceArc<Patterns>,
    ranges: Ranges,
    limit_ms: u64,
) -> Term<'_> {
    matches(env, parsed, patterns, ranges, limit(limit_ms))
}

#[rustler::nif]
fn work(parsed: ResourceArc<Parsed>) -> usize {
    parsed.work
}

#[rustler::nif(name = "error_nif")]
fn error(parsed: ResourceArc<Parsed>) -> bool {
    parsed.tree().root_node().has_error()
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

/// What a normal scheduler is given, and how many bytes are few enough to try there: a parse takes
/// 100 to 300 ns a byte, a query about 60.
const QUICK: Duration = Duration::from_millis(1);
const FEW_PARSED: usize = 2_048;
const FEW_ASKED: usize = 16_384;

fn limit(ms: u64) -> Until {
    Until::after(Duration::from_millis(ms))
}

/// How many bytes a query is asked about.
fn asked(parsed: &Parsed, ranges: &Ranges) -> usize {
    match ranges {
        None => parsed.source.len(),
        Some(ranges) => ranges
            .iter()
            .map(|(from, to)| to.saturating_sub(*from))
            .sum(),
    }
}

/// Do `what` on a normal scheduler, if there is `few` enough to do for that, and tell it how much
/// of a time slice (a millisecond) it took, so the caller's process gives way as it would have for
/// as much Elixir.
fn quickly<'a>(
    env: Env<'a>,
    few: bool,
    limit_ms: u64,
    what: impl FnOnce(Until) -> Term<'a>,
) -> Term<'a> {
    if !few {
        return Failed::Timeout.encode(env);
    }

    let start = Instant::now();
    let term = what(Until::after(QUICK.min(Duration::from_millis(limit_ms))));
    let percent = (start.elapsed().as_micros() / 10).clamp(1, 100) as i32;
    rustler::schedule::consume_timeslice(env, percent);
    term
}

rustler::init!("Elixir.TreeSitterWasm");
