# tree_sitter_wasm

A native [tree-sitter](https://tree-sitter.github.io/) highlighter NIF for the
BEAM that loads **portable grammar `.wasm`** at runtime.

Every existing BEAM tree-sitter binding links grammars *statically* at compile
time — add a language, recompile the NIF. This package instead embeds the
tree-sitter runtime (the `tree-sitter` crate's `wasm` feature pulls in
`wasmtime`) and loads a grammar `.wasm` — built once by `tree-sitter build
--wasm` (wasi-sdk) — at runtime. One small, stable NIF; grammars are portable
data.

It returns **capture spans** — `{byte_start, byte_end, capture_name}` — which is
the engine↔theme contract (the caller maps capture names to colors).

Two steps: compile a grammar once into a reusable handle, then highlight many
times against it.

```elixir
wasm = File.read!("tree-sitter-json.wasm")   # `tree-sitter build --wasm`
scm  = File.read!("highlights.scm")          # the grammar's query

{:ok, g} = TreeSitterWasm.load_grammar(wasm, "json", scm)
TreeSitterWasm.highlight(g, ~s({"n": 42}))
#=> {:ok, [{1, 4, "string.special.key"}, {1, 4, "string"}, {7, 9, "number"}]}

TreeSitterWasm.highlight(g, huge_input, 50)    # bound the parse to 50 ms
#=> {:error, :timeout}

TreeSitterWasm.load_grammar("garbage", "json", scm)
#=> {:error, "load_language(json): WasmError { kind: Parse, ... }"}   # no crash
```

## Status

Early — extracted from a load-path spike. The compiled grammar (parser + wasm
store + query) is cached in a `ResourceArc`, so only `highlight/2,3` runs per
call; it executes on a dirty CPU scheduler, bounds the parse with a wall-clock
deadline (`{:error, :timeout}`), and returns an `{:error, reason}` tuple for any
failure rather than crashing the VM. Concurrent `highlight` calls on one grammar
serialize on a mutex (cache one handle per language).

**The compile cache.** `load_grammar(wasm, name, scm, cache_dir: dir)` keeps
wasmtime's compiled code for each grammar in `dir`, so the next load of the same
`.wasm`, in this VM or a later one, skips compiling it. Measured on 8 cores:
loading tree-sitter-elixir's 1.4 MB `parser.wasm` takes about 145 ms to compile
and 5 ms from the cache, and JSON's 6 KB grammar 9 ms and 0.4 ms. What's left of
Elixir's load (about 67 ms) is compiling its `highlights.scm` query, which the
cache doesn't cover. Entries are keyed on wasmtime's version and compiler
settings, so an upgraded NIF compiles afresh; an entry that won't load is
compiled again; a directory that can't be used means no cache, never an error.

**Not yet done (planned):** incremental reparse via a persistent `Tree` (edits
re-use the prior tree); precompiled distribution via `rustler_precompiled`.

## Requirements

- Rust toolchain (the NIF compiles `wasmtime` — first build is slow).
- The `tree-sitter` **CLI** (`cargo install tree-sitter-cli`) is needed only to
  *build* grammars to `.wasm`, not at runtime. Pin the CLI to the same
  `0.26.x` as this crate's `tree-sitter` dependency (the grammar↔runtime ABI
  must match).

## License

[Apache-2.0](LICENSE). The test fixtures (a tree-sitter-json grammar and its query)
keep their MIT licence; see [NOTICE](NOTICE).
