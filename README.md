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

Compile a grammar once into a reusable handle, then highlight against it:

```elixir
wasm = File.read!("tree-sitter-json.wasm")   # `tree-sitter build --wasm`
scm  = File.read!("highlights.scm")          # the grammar's query

{:ok, g} = TreeSitterWasm.load_grammar(wasm, "json", scm)
TreeSitterWasm.highlight(g, ~s({"n": 42}))
#=> {:ok, [{1, 4, "string.special.key"}, {1, 4, "string"}, {6, 8, "number"}]}

TreeSitterWasm.load_grammar("garbage", "json", scm)
#=> {:error, "load_language(json): WasmError { kind: Parse, ... }"}   # no crash
```

An editor keeps the tree instead, asks it about the bytes on screen, and parses
only what changed:

```elixir
{:ok, tree} = TreeSitterWasm.parse(g, text)
{:ok, spans} = TreeSitterWasm.spans(tree, [{from, to}])

{:ok, tree} = TreeSitterWasm.parse(g, edited, after: tree)
```

- **`parse/3`** gives a tree: a reference that never changes, so any number of
  processes read it at once, and the memory goes with the last reference.
  `:after` takes the tree of an earlier version of the text. The edit between the
  two is found by comparing them, so there is none to get wrong. `:ranges` reads
  only some of the bytes, as if the rest weren't there: for one language's parts
  of a text in another.
- **`spans/3`** gives the captures over the bytes asked about: those of the whole
  text that overlap them.
- **`load_query/2`** and **`matches/4`** ask a query of your own, such as one that
  finds the other languages in a text. Each match comes whole.

- **Locals.** `load_grammar(wasm, name, scm, locals: locals_scm)` loads the
  grammar's `locals.scm` too. Each tree then knows which of its names are local,
  worked out as tree-sitter's own highlighter does it (`tree-sitter-highlight`
  0.26.9, rule for rule). `spans/3` leaves out, for a local, the captures of a
  pattern marked `#is-not? local` (Ruby's "an identifier is a method call"), and
  gives a reference its definition's captures, so a parameter's uses look like
  the parameter. `locals/2` says what the locals are, for tests and for looking
  a tree over: it reads the whole table, wherever it is asked about.

  Two of upstream's rules aren't followed, and neither changes anything in the
  four grammars geex's catalog has locals for (0 cases in 1.06 M highlighted
  nodes of real files): upstream doesn't check a local's *first* capture for
  `#is-not? local`, only those after it, so a local whose captures are all
  marked keeps the first, where here it has none; and upstream ties a node's
  locals to its captures only while they come in a row, so another node's
  capture between them makes it no local there, where here it is one. And the
  captures are taken by the byte they start at, then by pattern, which is close
  to the order tree-sitter's cursor gives them but not the same: a later
  pattern's capture can come out before an earlier pattern's capture of a node
  inside it, at the same byte, once the later one's match is finished while the
  earlier one's has captured nothing yet. Only there can the walks differ: when
  one of the two is a scope, for instance, it opens before the other capture in
  one walk and after it in the other. There is no such case in those four
  grammars' locals, geex's additions to them included: 0 differences over the
  verifier's 1,758 files.

  They are worked out for all of the text when it is parsed, inside the same
  call, within the same limit, after the parser is given back: a definition at
  the top of a file changes the colour of every use below, so they are never
  carried over from the tree before. That is about what asking a query about
  the whole text costs: 12 ms for `lodash.js` (546 KB) and 88 ms for 2.3 MB of
  JavaScript, beside a reparse of 0.6 and 2.6 ms; 22 ms for 400 KB of Ruby. If
  they don't fit the limit the parse is `{:error, :timeout}`, never a tree
  without them; `parse(grammar, text, locals: false)` leaves them out, for a
  text too big to pay that on every edit. A reference's definition is looked up once in the tree's life,
  those near each other in one query: a screen of 5,000 references to
  definitions far above costs its first `spans/3` 14 ms.

What that saves, measured on 8 cores:

| text | parsed whole | after a one-character edit | spans of it all | of 3,000 bytes |
| --- | --- | --- | --- | --- |
| TypeScript, 474 KB | 73 ms | 0.7 ms | 42 ms | 0.3 ms |
| JSON, 199 KB | 16 ms | 1.9 ms | 8.2 ms | 0.1 ms |
| Elixir, 242 KB | 62 ms | 34 ms | 22 ms | 0.3 ms |
| Markdown, 645 KB | 206 ms | 65 ms | 28 ms | 0.1 ms |

How much of a tree is used again is up to the grammar: the parser can't reuse
what it read while the grammar was still ambiguous, which is much of Elixir and
of Markdown. A tree takes some 10 to 60 times the text's size in memory.

Every parse and query has a limit (`{:error, :timeout}`). Small ones are tried
on the caller's scheduler for up to a millisecond; the rest run on a thread of
their own, whose answer the caller waits for as for a message. So no call holds
a scheduler for longer, nor a dirty one: those are few, and the VM collects big
heaps' garbage there too. Any failure is an `{:error, reason}`, never a crash,
and a text can be nested as deep as it likes: tree-sitter calls itself for each
level of some, which ran out of a scheduler's stack and ended the VM, and the
thread has a stack for it. A text made for that can still overrun its limit, by
up to a second, or by more within one token: the module's docs say how. One text
at a time is parsed per grammar handle (cache one per language), and the others
wait their turn, which isn't taken off their limit; queries don't wait for each
other.

**The compile cache.** `load_grammar(wasm, name, scm, cache_dir: dir)` keeps
wasmtime's compiled code for each grammar in `dir`, so the next load of the same
`.wasm`, in this VM or a later one, skips compiling it. Measured on 8 cores:
loading tree-sitter-elixir's 1.4 MB `parser.wasm` takes about 145 ms to compile
and 5 ms from the cache, and JSON's 6 KB grammar 9 ms and 0.4 ms. What's left of
Elixir's load (about 67 ms) is compiling its `highlights.scm` query, which the
cache doesn't cover. Entries are keyed on wasmtime's version and compiler
settings, so an upgraded NIF compiles afresh; an entry that won't load is
compiled again; a directory that can't be used means no cache, never an error.

**Not yet done:** precompiled distribution via `rustler_precompiled`.

**tree-sitter itself** is built from `native/tree_sitter_wasm/vendor/tree-sitter`:
version 0.26.9 as published, with one line changed. Its last step copied all it
had read once for each way a text could be read, without a look at the clock, so
128 KB of Python signatures pasted into one Markdown paragraph took 24 s and
5.6 GB. It takes 64 ways at most now, and that text 0.4 s; over 1 GB of files of
17 languages, every tree is the same as before.

## Requirements

- Rust toolchain (the NIF compiles `wasmtime` — first build is slow).
- The `tree-sitter` **CLI** (`cargo install tree-sitter-cli`) is needed only to
  *build* grammars to `.wasm`, not at runtime. Pin the CLI to the same
  `0.26.x` as this crate's `tree-sitter` dependency (the grammar↔runtime ABI
  must match).

## License

[Apache-2.0](LICENSE). The copy of tree-sitter and the test fixtures (a
tree-sitter-json grammar and its query, and tree-sitter-markdown's inline grammar)
keep their MIT licences; see [NOTICE](NOTICE).
