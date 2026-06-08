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

  Returns `{:ok, grammar}` or `{:error, reason}` (a human-readable string;
  malformed bytes are rejected, never crash the VM).
  """
  @spec load_grammar(binary(), String.t(), String.t()) :: {:ok, grammar()} | {:error, String.t()}
  def load_grammar(_grammar_wasm, _grammar_name, _highlights_scm),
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
