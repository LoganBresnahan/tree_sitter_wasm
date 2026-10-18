defmodule TreeSitterWasmTest do
  use ExUnit.Case, async: true

  # Frozen fixtures: a portable grammar built once by `tree-sitter build --wasm`
  # (wasi-sdk) + the grammar's highlights query. Pinned so the test is
  # self-contained and deterministic.
  @wasm File.read!(Path.join(__DIR__, "fixtures/tree-sitter-json.wasm"))
  @scm File.read!(Path.join(__DIR__, "fixtures/json-highlights.scm"))
  @src ~s({"greet": "hi\\n", "n": 42, "arr": [true, null, 3.14]})

  defp grammar! do
    assert {:ok, g} = TreeSitterWasm.load_grammar(@wasm, "json", @scm)
    g
  end

  test "load_grammar compiles a portable grammar.wasm into a reusable handle" do
    assert {:ok, _g} = TreeSitterWasm.load_grammar(@wasm, "json", @scm)
  end

  test "highlight returns capture spans = the {byte_start, byte_end, capture} contract" do
    assert {:ok, spans} = TreeSitterWasm.highlight(grammar!(), @src)
    assert length(spans) == 12

    assert Enum.all?(spans, fn {s, e, c} ->
             is_integer(s) and is_integer(e) and s < e and is_binary(c)
           end)

    caps = spans |> Enum.map(&elem(&1, 2)) |> Enum.uniq()
    assert "number" in caps
    assert "escape" in caps
    assert "constant.builtin" in caps

    assert Enum.any?(spans, fn {s, e, c} ->
             c == "number" and binary_part(@src, s, e - s) == "42"
           end)
  end

  test "a cached grammar handle is reusable across many highlight calls" do
    g = grammar!()
    assert {:ok, a} = TreeSitterWasm.highlight(g, @src)
    assert {:ok, b} = TreeSitterWasm.highlight(g, ~s({"x": 1}))
    assert {:ok, ^a} = TreeSitterWasm.highlight(g, @src)
    assert a != b
  end

  test "a tiny parse comfortably beats a generous deadline" do
    assert {:ok, spans} = TreeSitterWasm.highlight(grammar!(), @src, 5_000)
    assert spans != []
  end

  test "a large parse under a zero deadline is cancelled as {:error, :timeout}" do
    # Big enough that tree-sitter's progress callback fires mid-parse; a 0 ms
    # deadline then cancels on the first check rather than crashing.
    big = "[" <> Enum.map_join(1..200_000, ",", fn _ -> "0" end) <> "]"
    assert {:error, :timeout} = TreeSitterWasm.highlight(grammar!(), big, 0)
  end

  test "a grammar stays correct after a cancelled parse (the cached parser is reset)" do
    # Regression: a cancelled parse leaves the cached parser halted mid-document;
    # without a reset the *next* parse on the same handle resumes and corrupts.
    g = grammar!()
    big = "[" <> Enum.map_join(1..200_000, ",", fn _ -> "0" end) <> "]"
    assert {:error, :timeout} = TreeSitterWasm.highlight(g, big, 0)

    assert {:ok, spans} = TreeSitterWasm.highlight(g, @src)
    assert length(spans) == 12
    assert Enum.all?(spans, fn {s, e, _c} -> s < e end)
  end

  test "load_grammar rejects non-grammar bytes with an error tuple, never crashing" do
    assert {:error, msg} = TreeSitterWasm.load_grammar("not a wasm module", "json", @scm)
    assert is_binary(msg)
    assert msg =~ "load_language"
  end

  describe "the compile cache (:cache_dir)" do
    setup do
      dir = Path.join(System.tmp_dir!(), "tsw_cache_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(dir) end)
      %{dir: dir}
    end

    test "keeps the compiled grammar on disk, and a cached load highlights the same", %{dir: dir} do
      assert {:ok, g} = TreeSitterWasm.load_grammar(@wasm, "json", @scm, cache_dir: dir)
      {:ok, spans} = TreeSitterWasm.highlight(g, @src)
      assert spans == elem(TreeSitterWasm.highlight(grammar!(), @src), 1)

      # The cache writes in the background.
      modules = Path.join(dir, "modules")

      assert Enum.any?(1..50, fn _ ->
               Process.sleep(20)
               Path.wildcard(Path.join(modules, "*/*")) != []
             end)

      assert {:ok, again} = TreeSitterWasm.load_grammar(@wasm, "json", @scm, cache_dir: dir)
      assert TreeSitterWasm.highlight(again, @src) == {:ok, spans}

      # An entry wasmtime can't load (another version's, or damaged) is compiled again, not run.
      for file <- Path.wildcard(Path.join(modules, "*/*")), Path.extname(file) != ".stats",
          do: File.write!(file, "not a compiled module")

      assert {:ok, fresh} = TreeSitterWasm.load_grammar(@wasm, "json", @scm, cache_dir: dir)
      assert TreeSitterWasm.highlight(fresh, @src) == {:ok, spans}
    end

    test "a directory it can't use means no cache, not an error", %{dir: dir} do
      File.write!(dir, "a file, not a directory")
      assert {:ok, g} = TreeSitterWasm.load_grammar(@wasm, "json", @scm, cache_dir: dir)
      assert {:ok, [_ | _]} = TreeSitterWasm.highlight(g, @src)

      under_a_file = Path.join(dir, "cache")
      assert {:ok, _} = TreeSitterWasm.load_grammar(@wasm, "json", @scm, cache_dir: under_a_file)
    end

    test "a bad grammar is still an error with a cache", %{dir: dir} do
      assert {:error, msg} = TreeSitterWasm.load_grammar("not wasm", "json", @scm, cache_dir: dir)
      assert msg =~ "load_language"
    end
  end

  test "load_grammar reports a bad highlights query as an error, not a crash" do
    assert {:error, msg} = TreeSitterWasm.load_grammar(@wasm, "json", "(this is not valid scm")
    assert is_binary(msg)
    assert msg =~ "query"
  end
end
