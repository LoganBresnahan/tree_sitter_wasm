defmodule TreeSitterWasm do
  @moduledoc """
  tree-sitter for the BEAM, with grammars loaded at run time (geex's ADR-0021 §7, ADR-0023 and
  ADR-0059).

  Loads a *portable* grammar `.wasm` (built by `tree-sitter build --wasm`, wasi-sdk) into the
  **native** tree-sitter runtime (the `tree-sitter` crate's `wasm` feature embeds `wasmtime`),
  parses a text with it, and returns the captures of the grammar's query as spans,
  `{byte_start, byte_end, capture_name}`.

      {:ok, grammar} = TreeSitterWasm.load_grammar(wasm_bytes, "json", scm)
      {:ok, tree} = TreeSitterWasm.parse(grammar, text)
      {:ok, spans} = TreeSitterWasm.spans(tree, [{from, to}])

      # after an edit, only what changed is parsed again
      {:ok, tree} = TreeSitterWasm.parse(grammar, new_text, after: tree)

  A grammar, a query and a tree are references: compiled or parsed once, never changed after,
  and good in any process, any number at a time. The memory goes when the last reference does.

  Every parse and query has a limit. A small one is tried on the caller's scheduler, for up to
  a millisecond. One that is big or needs longer, and every load, is done on a thread of its own,
  which sends the caller the answer, so no scheduler is kept waiting for any of them, a dirty one
  neither. A caller that is killed meanwhile leaves the thread to finish within its limit. A
  call that the system has no thread for returns `{:error, :system_limit}`.

  ## What a limit doesn't stop

  tree-sitter looks at the clock between its steps. In files people wrote, up to 600 KB of 16
  languages, that stopped a parse no more than 20 ms past its limit, and a query 1 ms. A few steps
  can be long in a text made for it:

  * one token: a grammar may read to the text's end to find it, and again for the next. 32 KB of
    NUL bytes in Bash take 11 s;
  * a step in a text that is all errors, nested thousands deep or can be read in many ways: up to
    a second, for 100 KB of it.

  A grammar parses one text at a time, so the others wait for it, however long that is, unless
  they are told not to (`parse/3`'s `:wait_ms`).

  ## Locals

  A grammar loaded with its `locals.scm` (`load_grammar/4`'s `:locals`) knows which names in a text
  are local: a tree's locals are worked out when it is parsed, as tree-sitter's own highlighter
  works them out, and `spans/3` leaves out, for a local, the captures of a pattern marked
  `#is-not? local`, and gives a reference the captures of its definition. `locals/2` says what
  they are.
  """
  use Rustler, otp_app: :tree_sitter_wasm, crate: "tree_sitter_wasm"

  @typedoc "A compiled grammar and its query."
  @type grammar :: reference()

  @typedoc "A query of your own over a grammar (`load_query/2`)."
  @type query :: reference()

  @typedoc "A text and its syntax tree (`parse/3`)."
  @type tree :: reference()

  @typedoc "A capture: `{byte_start, byte_end, capture_name}`."
  @type span :: {non_neg_integer(), non_neg_integer(), String.t()}

  @typedoc "Bytes of a text, `{from, to}`, without the one at `to`."
  @type range :: {non_neg_integer(), non_neg_integer()}

  @typedoc """
  A local name in a tree (`locals/2`): a definition, or a reference with the bytes of the
  definition it resolved to.
  """
  @type local ::
          {non_neg_integer(), non_neg_integer(), :definition | range()}

  # The default limit. Generous: it only guards against pathological input.
  @default_timeout_ms 5_000

  @doc """
  Compile a portable grammar once into a reusable handle.

  * `grammar_wasm` — bytes of a `tree-sitter build --wasm` artifact
  * `grammar_name` — the language name (resolves the `tree_sitter_<name>` export)
  * `highlights_scm` — the grammar's `highlights.scm` query

  Options:

  * `:cache_dir` — a directory where wasmtime keeps compiled grammars, so the next load of the
    same `.wasm` (in this VM or a later one) skips compiling it: for a 1.4 MB grammar, about
    150 ms becomes a few. A directory that can't be created or used means no cache, never an
    error. Entries are keyed on wasmtime's version, so an upgraded NIF compiles afresh.
  * `:locals` — the grammar's `locals.scm`. Its captures are tree-sitter's: `local.scope` (with
    `#set! local.scope-inherits false` for one that doesn't take in the names around it),
    `local.definition`, `local.definition-value` and `local.reference`. Each tree parsed with the
    grammar then has its locals, and `spans/3` gives each capture what they make it.

  Returns `{:ok, grammar}`, or `{:error, message}`, what the engine has against it (malformed
  bytes are rejected, never crash the VM; a query it won't take, the locals' too, is an error).
  """
  @spec load_grammar(binary(), String.t(), String.t(), keyword()) ::
          {:ok, grammar()} | {:error, :system_limit | String.t()}
  def load_grammar(grammar_wasm, grammar_name, highlights_scm, opts \\ []) do
    cache_dir =
      case Keyword.get(opts, :cache_dir) do
        nil -> ""
        dir -> Path.expand(dir)
      end

    queries = {highlights_scm, Keyword.get(opts, :locals)}
    answer(&load_grammar_nif(&1, grammar_wasm, grammar_name, queries, cache_dir))
  end

  @doc """
  Compile a query of your own for `grammar`, for `matches/4`: besides the one the grammar was
  loaded with, which is what `spans/3` asks.
  """
  @spec load_query(grammar(), String.t()) ::
          {:ok, query()} | {:error, :system_limit | String.t()}
  def load_query(grammar, scm), do: answer(&load_query_nif(&1, grammar, scm))

  @doc """
  Parse `source` into a tree. The tree keeps its own copy of the text.

  Options:

  * `:after` — a tree of an earlier version of this text. What changed since is found by
    comparing the two texts, and the rest of the tree is used again, so after an edit the parse
    costs about what changed (some grammars let less be used again: their own ambiguity). A tree
    by another grammar is left aside. The tree can, now and then, differ from one parsed without
    it: around a syntax error, and anywhere with a grammar that decides by text further on and
    doesn't tell tree-sitter so, as tree-sitter-markdown's inline one does. A parse without
    `:after` is the same each time.
  * `:ranges` — the bytes to read, in order and none overlapping, as if the rest weren't there:
    for one language's parts of a text in another. Two that touch are read as one. Every span
    keeps its place in `source`.
  * `:timeout_ms` — the limit (#{@default_timeout_ms}), from when it has the grammar's parser,
    which parses one text at a time. With a grammar that has locals, they are worked out within it
    too, after the parse, for the whole text: if they don't fit, the parse is `{:error, :timeout}`,
    never a tree without them.
  * `:locals` — `false` for a tree without locals, as with a grammar that has none (`true`). They
    cost about a query of the whole text with each parse, after an edit too: a caller can leave
    them out of a text too big for that, say.
  * `:wait_ms` — how long to wait for that (`:infinity`). With 0 it takes the parser only if no
    other text has it.

  Returns `{:ok, tree}`, `{:error, :timeout}`, `{:error, :busy}` when its turn didn't come within
  `:wait_ms`, or `{:error, message}`.
  """
  @spec parse(grammar(), binary(), keyword()) ::
          {:ok, tree()} | {:error, :timeout | :busy | :system_limit | String.t()}
  def parse(grammar, source, opts \\ []) when is_binary(source) do
    last = Keyword.get(opts, :after)
    ranges = Keyword.get(opts, :ranges)
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)
    wait_ms = Keyword.get(opts, :wait_ms, :infinity)
    limits = {timeout_ms, if(wait_ms != :infinity, do: wait_ms), Keyword.get(opts, :locals, true)}

    answer(&parse_nif(&1, grammar, source, last, ranges, limits))
  end

  @doc """
  The captures of the grammar's query over the bytes `ranges` (in order, none overlapping), or
  over the whole text (`:all`).

  They come in the order they start, the wider first. Of the same bytes an outer node's come
  before an inner one's, and one node's as the query has them.

  They are those of the whole text that overlap the ranges, so a screen's worth costs the screen,
  whatever the file's size. Two things are left out: a capture of no bytes, and most of those from
  far up. Where more than 64 nodes lie around the same bytes, each in the next, the query looks in
  the innermost 64, and at the nearest of each kind further out.

  A pattern can be so loose that what it finds depends on where the search starts: two wildcards
  side by side, `((_) @a (_) @b)`, can miss a match that begins before the ranges.

  With locals (`load_grammar/4`'s `:locals`), as tree-sitter's highlighter has it:

  * a local (a definition, or a reference to a definition that has a capture) has none of the
    patterns marked `#is-not? local`;
  * a reference that resolved has, instead of its own captures, those on its definition's node
    (without the marked ones), over its own bytes, each in its pattern's place. A definition is
    looked up once in the tree's life, by the first call that needs it (`looked_up/1`).

  Returns `{:ok, spans}`, `{:error, :timeout}` past `timeout_ms`, or `{:error, message}` for
  ranges out of order.
  """
  @spec spans(tree(), [range()] | :all, non_neg_integer()) ::
          {:ok, [span()]} | {:error, :timeout | :system_limit | String.t()}
  def spans(tree, ranges \\ :all, timeout_ms \\ @default_timeout_ms) do
    ranges = if ranges != :all, do: ranges
    answer(&spans_nif(&1, tree, ranges, timeout_ms))
  end

  @doc """
  The matches of `query` that touch the bytes `ranges` (as `spans/3` takes them), each whole: the
  list of all its captures, those outside the ranges too. One that touches two ranges is there
  for each.

  Returns `{:ok, matches}`, `{:error, :timeout}`, or `{:error, message}` for ranges out of order
  or a query of another grammar than the tree's.
  """
  @spec matches(tree(), query(), [range()] | :all, non_neg_integer()) ::
          {:ok, [[span()]]} | {:error, :timeout | :system_limit | String.t()}
  def matches(tree, query, ranges \\ :all, timeout_ms \\ @default_timeout_ms) do
    ranges = if ranges != :all, do: ranges
    answer(&matches_nif(&1, tree, query, ranges, timeout_ms))
  end

  @doc """
  The tree's locals over the bytes `ranges` (as `spans/3` takes them), in the order they start:
  `{from, to, :definition}`, or `{from, to, {def_from, def_to}}` for a reference that resolved to
  the definition at those bytes. A reference that resolved to nothing isn't there. `nil` for a
  tree whose grammar has no locals.

  The table is the tree's, worked out when it was parsed: this only reads it, all of it, on the
  calling scheduler, whatever `ranges` asks: it is for tests and for looking a tree over, not for
  each frame (about 40 ms for 400,000 locals). `spans/3` is what draws them.
  """
  @spec locals(tree(), [range()] | :all) :: [local()] | nil
  def locals(tree, ranges \\ :all), do: locals_nif(tree, if(ranges != :all, do: ranges))

  @doc """
  How many definitions `spans/3` has looked up in the tree so far, to give a reference its
  definition's captures: each once in the tree's life, whatever the calls. A test can hold a
  frame's work to it.
  """
  @spec looked_up(tree()) :: non_neg_integer()
  def looked_up(_tree), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  How much parsing made the tree: how often the parser asked whether to go on, which it does
  every hundred steps. It is the same for the same parse whatever else the machine does, so a
  test can hold a parse to it.
  """
  @spec work(tree()) :: non_neg_integer()
  def work(_tree), do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  How much querying the tree has taken so far, `spans/3` and `matches/4` and the locals when it was
  made: how often a query asked whether to go on, which its cursor does every hundred steps and the
  loop over its matches after each. As `work/1` is for a parse, it is the same for the same calls
  whatever else the machine does, but for how far a deadline lets one go, so a test can hold a
  deadline to it.
  """
  @spec query_work(tree()) :: non_neg_integer()
  def query_work(_tree), do: :erlang.nif_error(:nif_not_loaded)

  @doc "Whether the tree has a syntax error in it."
  @spec error?(tree()) :: boolean()
  def error?(tree), do: error_nif(tree)

  @doc """
  Highlight `source` from nothing, keeping no tree: `parse/3`, then `spans/3` of all of it, each
  within `timeout_ms` milliseconds.

  Returns `{:ok, [span]}`, `{:error, :timeout}`, or `{:error, message}`.
  """
  @spec highlight(grammar(), binary(), non_neg_integer()) ::
          {:ok, [span()]} | {:error, :timeout | :system_limit | String.t()}
  def highlight(grammar, source, timeout_ms \\ @default_timeout_ms) do
    with {:ok, tree} <- parse(grammar, source, timeout_ms: timeout_ms),
         do: spans(tree, :all, timeout_ms)
  end

  ## The NIF (`native/tree_sitter_wasm`)

  # What `call` gives there and then, or what the thread it started sends.
  defp answer(call) do
    reference = make_ref()

    case call.(reference) do
      :started ->
        receive do
          {^reference, answer} -> answer
        end

      answer ->
        answer
    end
  end

  defp load_grammar_nif(_reference, _grammar_wasm, _grammar_name, _queries, _cache_dir),
    do: :erlang.nif_error(:nif_not_loaded)

  defp locals_nif(_tree, _ranges), do: :erlang.nif_error(:nif_not_loaded)

  defp load_query_nif(_reference, _grammar, _scm), do: :erlang.nif_error(:nif_not_loaded)

  defp parse_nif(_reference, _grammar, _source, _last, _ranges, _limits),
    do: :erlang.nif_error(:nif_not_loaded)

  defp spans_nif(_reference, _tree, _ranges, _timeout_ms), do: :erlang.nif_error(:nif_not_loaded)

  defp matches_nif(_reference, _tree, _query, _ranges, _timeout_ms),
    do: :erlang.nif_error(:nif_not_loaded)

  defp error_nif(_tree), do: :erlang.nif_error(:nif_not_loaded)
end
