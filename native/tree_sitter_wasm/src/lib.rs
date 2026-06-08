//! ARCH-1 tree-sitter highlighter NIF (ADR-0021 §7 / ADR-0023 point 8).
//!
//! Wraps the load path proven in the pure-Rust spike: a portable grammar
//! `.wasm` (wasi-sdk) -> native tree-sitter runtime (embedded wasmtime) via
//! `WasmStore::load_language` -> parse -> `highlights.scm` capture spans, which
//! are geex's `Highlight` contract `{byte_start, byte_end, capture_name}`.

use rustler::{Binary, Encoder, Env, Term};
use streaming_iterator::StreamingIterator;
use tree_sitter::{wasmtime::Engine, Parser, Query, QueryCursor, WasmStore};

mod atoms {
    rustler::atoms! { ok, error }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn highlight<'a>(
    env: Env<'a>,
    grammar: Binary<'a>,
    name: String,
    scm: String,
    src: String,
) -> Term<'a> {
    match run(grammar.as_slice(), &name, &scm, &src) {
        Ok(spans) => (atoms::ok(), spans).encode(env),
        Err(e) => (atoms::error(), e).encode(env),
    }
}

/// Returns capture spans `(byte_start, byte_end, capture_name)`. Any failure
/// (bad wasm, ABI skew, bad query) becomes a human-readable `Err(String)` — the
/// NIF never panics across the BEAM boundary.
fn run(grammar: &[u8], name: &str, scm: &str, src: &str) -> Result<Vec<(usize, usize, String)>, String> {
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

    let tree = parser
        .parse(src, None)
        .ok_or_else(|| "parse returned None".to_string())?;

    let query = Query::new(&language, scm).map_err(|e| format!("query: {e:?}"))?;
    let names = query.capture_names();
    let mut cursor = QueryCursor::new();
    let bytes = src.as_bytes();
    let mut caps = cursor.captures(&query, tree.root_node(), bytes);

    let mut spans = Vec::new();
    while let Some((mat, idx)) = caps.next() {
        let cap = mat.captures[*idx];
        let r = cap.node.byte_range();
        spans.push((r.start, r.end, names[cap.index as usize].to_string()));
    }
    Ok(spans)
}

rustler::init!("Elixir.TreeSitterWasm");
