//! ARCH-1 tree-sitter highlighter NIF (ADR-0021 §7 / ADR-0023 point 8).
//!
//! A portable grammar `.wasm` (wasi-sdk) is loaded into the native tree-sitter
//! runtime (embedded wasmtime) via `WasmStore::load_language`, then queried with
//! `highlights.scm` to yield capture spans `{byte_start, byte_end, capture}` —
//! geex's `Highlight` contract.
//!
//! Two-step API so the expensive work (compiling the grammar wasm + the query)
//! happens **once** and is cached in a `ResourceArc`:
//!
//!   * `load_grammar(wasm, name, scm) -> {:ok, grammar} | {:error, msg}`
//!   * `highlight(grammar, src, timeout_ms) -> {:ok, spans} | {:error, msg | :timeout}`
//!
//! `highlight` runs on a dirty CPU scheduler and bounds the parse with a wall
//! clock deadline (a runaway/pathological input can't pin a scheduler forever).

use std::ops::ControlFlow;
use std::sync::Mutex;
use std::time::{Duration, Instant};

use rustler::{Binary, Encoder, Env, ResourceArc, Term};
use streaming_iterator::StreamingIterator;
use tree_sitter::{
    wasmtime::Engine, Language, ParseOptions, ParseState, Parser, Query, QueryCursor, WasmStore,
};

mod atoms {
    rustler::atoms! { ok, error, timeout }
}

/// A compiled, reusable grammar: a parser with the grammar's wasm store + the
/// compiled highlights query. `parse` needs `&mut`, and a `ResourceArc` only
/// hands out `&`, so the mutable state lives behind a `Mutex` — concurrent
/// `highlight` calls on the same grammar serialize (correct; a single grammar
/// is cheap to parse, and callers cache one ref per language).
pub struct Grammar {
    inner: Mutex<GrammarInner>,
}

struct GrammarInner {
    parser: Parser,
    query: Query,
    // Keep the (refcounted) Language alive for as long as the parser/query that
    // reference it.
    _language: Language,
}

#[rustler::resource_impl]
impl rustler::Resource for Grammar {}

enum HlError {
    Timeout,
    Msg(String),
}

#[rustler::nif(schedule = "DirtyCpu")]
fn load_grammar<'a>(env: Env<'a>, grammar: Binary<'a>, name: String, scm: String) -> Term<'a> {
    match build(grammar.as_slice(), &name, &scm) {
        Ok(g) => (atoms::ok(), ResourceArc::new(g)).encode(env),
        Err(e) => (atoms::error(), e).encode(env),
    }
}

fn build(grammar: &[u8], name: &str, scm: &str) -> Result<Grammar, String> {
    let engine = Engine::default();
    let mut store = WasmStore::new(&engine).map_err(|e| format!("wasm_store: {e:?}"))?;
    let language = store
        .load_language(name, grammar)
        .map_err(|e| format!("load_language({name}): {e:?}"))?;

    let mut parser = Parser::new();
    parser
        .set_wasm_store(store)
        .map_err(|e| format!("set_wasm_store: {e:?}"))?;
    parser
        .set_language(&language)
        .map_err(|e| format!("set_language: {e:?}"))?;

    let query = Query::new(&language, scm).map_err(|e| format!("query: {e:?}"))?;

    Ok(Grammar {
        inner: Mutex::new(GrammarInner {
            parser,
            query,
            _language: language,
        }),
    })
}

#[rustler::nif(schedule = "DirtyCpu")]
fn highlight<'a>(
    env: Env<'a>,
    grammar: ResourceArc<Grammar>,
    src: String,
    timeout_ms: u64,
) -> Term<'a> {
    match run(&grammar, &src, timeout_ms) {
        Ok(spans) => (atoms::ok(), spans).encode(env),
        Err(HlError::Timeout) => (atoms::error(), atoms::timeout()).encode(env),
        Err(HlError::Msg(m)) => (atoms::error(), m).encode(env),
    }
}

fn run(grammar: &Grammar, src: &str, timeout_ms: u64) -> Result<Vec<(usize, usize, String)>, HlError> {
    let mut inner = grammar
        .inner
        .lock()
        .map_err(|_| HlError::Msg("grammar mutex poisoned".into()))?;
    let GrammarInner { parser, query, .. } = &mut *inner;

    let bytes = src.as_bytes();
    let len = bytes.len();

    // Bound the parse: cancel once the wall clock passes the deadline.
    let deadline = Instant::now() + Duration::from_millis(timeout_ms);
    let mut on_progress =
        |_s: &ParseState| -> ControlFlow<()> {
            if Instant::now() >= deadline {
                ControlFlow::Break(())
            } else {
                ControlFlow::Continue(())
            }
        };
    let opts = ParseOptions::new().progress_callback(&mut on_progress);

    let tree = match parser.parse_with_options(
        &mut |i, _| (i < len).then(|| &bytes[i..]).unwrap_or_default(),
        None,
        Some(opts),
    ) {
        Some(tree) => tree,
        None => {
            // A cancelled (or otherwise incomplete) parse leaves this cached
            // parser halted mid-document; the next call would resume it and
            // corrupt the result. Reset so the next highlight starts fresh.
            let timed_out = Instant::now() >= deadline;
            parser.reset();
            return if timed_out {
                Err(HlError::Timeout)
            } else {
                Err(HlError::Msg("parse returned None".into()))
            };
        }
    };

    let names = query.capture_names();
    let mut cursor = QueryCursor::new();
    let mut caps = cursor.captures(query, tree.root_node(), bytes);

    let mut spans = Vec::new();
    while let Some((mat, idx)) = caps.next() {
        let cap = mat.captures[*idx];
        let r = cap.node.byte_range();
        spans.push((r.start, r.end, names[cap.index as usize].to_string()));
    }
    Ok(spans)
}

rustler::init!("Elixir.TreeSitterWasm");
