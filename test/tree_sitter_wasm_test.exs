defmodule TreeSitterWasmTest do
  use ExUnit.Case, async: true

  # Frozen fixtures: a portable grammar built once by `tree-sitter build --wasm`
  # (wasi-sdk) + the grammar's highlights query. Pinned so the test is
  # self-contained and deterministic.
  @wasm File.read!(Path.join(__DIR__, "fixtures/tree-sitter-json.wasm"))
  @scm File.read!(Path.join(__DIR__, "fixtures/json-highlights.scm"))
  @src ~s({"greet": "hi\\n", "n": 42, "arr": [true, null, 3.14]})

  test "loads a portable grammar.wasm into the native runtime and returns capture spans" do
    assert {:ok, spans} = TreeSitterWasm.highlight(@wasm, "json", @scm, @src)

    # The contract: {byte_start, byte_end, capture_name}, non-empty, ordered range.
    assert length(spans) == 12

    assert Enum.all?(spans, fn {s, e, c} ->
             is_integer(s) and is_integer(e) and s < e and is_binary(c)
           end)

    caps = spans |> Enum.map(&elem(&1, 2)) |> Enum.uniq()
    assert "number" in caps
    assert "escape" in caps
    assert "constant.builtin" in caps
    assert "string" in caps

    # Spans index real source slices.
    assert Enum.any?(spans, fn {s, e, c} ->
             c == "number" and binary_part(@src, s, e - s) == "42"
           end)

    assert Enum.any?(spans, fn {s, e, c} ->
             c == "escape" and binary_part(@src, s, e - s) == "\\n"
           end)
  end

  test "rejects non-grammar bytes with an error tuple, never crashing the VM" do
    assert {:error, msg} = TreeSitterWasm.highlight("not a wasm module", "json", @scm, @src)
    assert is_binary(msg)
    assert msg =~ "load_language"
  end

  test "reports a bad highlights query as an error, not a crash" do
    assert {:error, msg} = TreeSitterWasm.highlight(@wasm, "json", "(this is not valid scm", @src)
    assert is_binary(msg)
    assert msg =~ "query"
  end
end
