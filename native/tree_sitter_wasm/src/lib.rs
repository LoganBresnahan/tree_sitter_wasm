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

use std::collections::HashMap;
use std::ops::ControlFlow;
use std::path::PathBuf;
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use rustler::{Binary, Encoder, Env, ResourceArc, Term};
use streaming_iterator::StreamingIterator;
use tree_sitter::{
    wasmtime::Engine, Language, ParseOptions, ParseState, Parser, Query, QueryCursor, WasmStore,
};
use wasmtime::{Cache, CacheConfig, Config};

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
    match build(grammar.as_slice(), &name, &scm, &cache_dir) {
        Ok(g) => (atoms::ok(), ResourceArc::new(g)).encode(env),
        Err(e) => (atoms::error(), e).encode(env),
    }
}

/// One engine per cache directory (and one with none), made on first use and shared by every
/// grammar after: an engine is thread-safe, and a cache starts a worker thread of its own.
///
/// A directory that can't be used (not absolute, not creatable) gets an engine with no cache,
/// never an error. The cache keys each module on wasmtime's version and the compiler's settings
/// (`Config::module_version`, the default), and checks the version again when loading one, so
/// another wasmtime never runs a stale artifact: it misses and compiles.
fn engine(cache_dir: &str) -> Engine {
    static ENGINES: OnceLock<Mutex<HashMap<String, Engine>>> = OnceLock::new();
    let engines = ENGINES.get_or_init(|| Mutex::new(HashMap::new()));
    let mut engines = engines
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());

    engines
        .entry(cache_dir.to_string())
        .or_insert_with(|| cached_engine(cache_dir).unwrap_or_else(Engine::default))
        .clone()
}

fn cached_engine(cache_dir: &str) -> Option<Engine> {
    if cache_dir.is_empty() {
        return None;
    }

    let mut cache_config = CacheConfig::new();
    cache_config.with_directory(PathBuf::from(cache_dir));
    let cache = Cache::new(cache_config).ok()?;
    let mut config = Config::new();
    config.cache(Some(cache));
    Engine::new(&config).ok()
}

fn build(grammar: &[u8], name: &str, scm: &str, cache_dir: &str) -> Result<Grammar, String> {
    let engine = engine(cache_dir);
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

fn run(
    grammar: &Grammar,
    src: &str,
    timeout_ms: u64,
) -> Result<Vec<(usize, usize, String)>, HlError> {
    let mut inner = grammar
        .inner
        .lock()
        .map_err(|_| HlError::Msg("grammar mutex poisoned".into()))?;
    let GrammarInner { parser, query, .. } = &mut *inner;

    let bytes = src.as_bytes();
    let len = bytes.len();

    // Bound the parse: cancel once the wall clock passes the deadline.
    let deadline = Instant::now() + Duration::from_millis(timeout_ms);
    let mut on_progress = |_s: &ParseState| -> ControlFlow<()> {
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
