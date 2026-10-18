defmodule TreeSitterWasm do
  @moduledoc """
  ARCH-1 tree-sitter highlighter NIF (ADR-0021 §7 / ADR-0023).

  Loads a *portable* grammar `.wasm` (built by `tree-sitter build --wasm`,
  wasi-sdk) into the **native** tree-sitter runtime — the `tree-sitter` crate's
  `wasm` feature embeds `wasmtime` — and returns capture spans. Those spans
  (`{byte_start, byte_end, capture_name}`) ARE geex's `Highlight` contract.

  Two steps so the expensive work (compiling the grammar wasm + the query) is
  done once and cached as an opaque grammar handle:

      {:ok, g} = TreeSitterWasm.load_grammar(wasm_bytes, "json", scm)
      {:ok, spans} = TreeSitterWasm.highlight(g, source)

  `highlight/3` runs on a dirty CPU scheduler and bounds the parse with a wall
  clock deadline so a pathological input can't pin a scheduler forever.
  """
  use Rustler, otp_app: :tree_sitter_wasm, crate: "tree_sitter_wasm"

  @typedoc "An opaque, reusable compiled-grammar handle (a NIF resource)."
  @type grammar :: reference()

  @typedoc "A highlight capture span: `{byte_start, byte_end, capture_name}`."
  @type span :: {non_neg_integer(), non_neg_integer(), String.t()}

  # Default parse deadline. Generous — it only guards against pathological input.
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

  Returns `{:ok, grammar}` or `{:error, reason}` (a human-readable string;
  malformed bytes are rejected, never crash the VM).
  """
  @spec load_grammar(binary(), String.t(), String.t(), keyword()) ::
          {:ok, grammar()} | {:error, String.t()}
  def load_grammar(grammar_wasm, grammar_name, highlights_scm, opts \\ []) do
    cache_dir =
      case Keyword.get(opts, :cache_dir) do
        nil -> ""
        dir -> Path.expand(dir)
      end

    load_grammar_nif(grammar_wasm, grammar_name, highlights_scm, cache_dir)
  end

  defp load_grammar_nif(_grammar_wasm, _grammar_name, _highlights_scm, _cache_dir),
    do: :erlang.nif_error(:nif_not_loaded)

  @doc """
  Highlight `source` with a compiled `grammar`, bounding the parse to
  `timeout_ms` milliseconds.

  Returns `{:ok, [span]}`, `{:error, :timeout}` if the parse exceeded the
  deadline, or `{:error, message}` for any other failure.
  """
  @spec highlight(grammar(), String.t(), non_neg_integer()) ::
          {:ok, [span()]} | {:error, :timeout | String.t()}
  def highlight(_grammar, _source, _timeout_ms), do: :erlang.nif_error(:nif_not_loaded)

  @doc "Highlight with the default parse deadline (#{@default_timeout_ms} ms)."
  @spec highlight(grammar(), String.t()) :: {:ok, [span()]} | {:error, :timeout | String.t()}
  def highlight(grammar, source), do: highlight(grammar, source, @default_timeout_ms)
end
