defmodule TreeSitterWasm do
  @moduledoc """
  ARCH-1 tree-sitter highlighter NIF (ADR-0021 §7 / ADR-0023).

  Loads a *portable* grammar `.wasm` (built by `tree-sitter build --wasm`,
  wasi-sdk) into the **native** tree-sitter runtime — the `tree-sitter` crate's
  `wasm` feature embeds `wasmtime` — and returns capture spans. Those spans
  (`{byte_start, byte_end, capture_name}`) ARE geex's `Highlight` contract.

  Spike scope (step ④): per-call Engine/Store/Parser (no caching), DirtyCpu
  scheduling. Follow-ups: cache the runtime in a `ResourceArc`, incremental
  reparse via a persistent `Tree`, and a parse deadline → `{:error, :timeout}`.
  """
  use Rustler, otp_app: :tree_sitter_wasm, crate: "tree_sitter_wasm"

  @typedoc "A highlight capture span: `{byte_start, byte_end, capture_name}`."
  @type span :: {non_neg_integer(), non_neg_integer(), String.t()}

  @doc """
  Highlight `source` using a portable grammar.

  * `grammar_wasm` — bytes of a `tree-sitter build --wasm` artifact
  * `grammar_name` — the language name (resolves the `tree_sitter_<name>` export)
  * `highlights_scm` — the grammar's `highlights.scm` query
  * `source` — the text to highlight

  Returns `{:ok, [span]}` or `{:error, reason}` (reason is a human-readable
  string; malformed bytes are rejected, never crash the VM).
  """
  @spec highlight(binary(), String.t(), String.t(), String.t()) ::
          {:ok, [span()]} | {:error, String.t()}
  def highlight(_grammar_wasm, _grammar_name, _highlights_scm, _source),
    do: :erlang.nif_error(:nif_not_loaded)
end
