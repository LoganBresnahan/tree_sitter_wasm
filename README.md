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

```elixir
wasm = File.read!("tree-sitter-json.wasm")   # `tree-sitter build --wasm`
scm  = File.read!("highlights.scm")          # the grammar's query
TreeSitterWasm.highlight(wasm, "json", scm, ~s({"n": 42}))
#=> {:ok, [{1, 4, "string.special.key"}, {1, 4, "string"}, {7, 9, "number"}]}

TreeSitterWasm.highlight("garbage", "json", scm, src)
#=> {:error, "load_language(json): WasmError { kind: Parse, ... }"}   # no crash
```

## Status

Early — extracted from a load-path spike. Proven: portable grammar load
(`WasmStore::load_language`), parse, and capture-span extraction via
`Query`/`QueryCursor`, all on the BEAM. The NIF runs on a dirty CPU scheduler
and returns an `{:error, reason}` tuple for any failure rather than crashing the
VM.

**Not yet done (planned):** cache the `Engine`/`Store`/`Parser` in a
`ResourceArc` (currently rebuilt per call); a parse **deadline** →
`{:error, :timeout}`; incremental reparse via a persistent `Tree`; precompiled
distribution via `rustler_precompiled`.

## Requirements

- Rust toolchain (the NIF compiles `wasmtime` — first build is slow).
- The `tree-sitter` **CLI** (`cargo install tree-sitter-cli`) is needed only to
  *build* grammars to `.wasm`, not at runtime. Pin the CLI to the same
  `0.26.x` as this crate's `tree-sitter` dependency (the grammar↔runtime ABI
  must match).

## License

MIT
