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
      for file <- Path.wildcard(Path.join(modules, "*/*")),
          Path.extname(file) != ".stats",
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

  # An array of `n` objects, some 60 bytes each.
  defp rows(n) do
    "[\n" <>
      Enum.map_join(1..n, ",\n", &~s(  {"id": #{&1}, "naïve": "a\\tb", "on": [true, null]})) <>
      "\n]"
  end

  defp parse!(grammar, text, opts \\ []) do
    assert {:ok, tree} = TreeSitterWasm.parse(grammar, text, opts)
    tree
  end

  defp spans!(tree, ranges \\ :all) do
    assert {:ok, spans} = TreeSitterWasm.spans(tree, ranges)
    spans
  end

  defp slices(spans, text), do: for({s, e, _} <- spans, do: binary_part(text, s, e - s))

  describe "a tree and its spans" do
    test "are what highlight/2 gives" do
      g = grammar!()
      assert spans!(parse!(g, @src)) == elem(TreeSitterWasm.highlight(g, @src), 1)
    end

    test "the spans over some bytes are those of the whole text that overlap them" do
      text = rows(80)
      tree = parse!(grammar!(), text)
      whole = spans!(tree)

      over = fn ranges ->
        Enum.filter(whole, fn {s, e, _} ->
          Enum.any?(ranges, fn {from, to} -> s < to and e > from end)
        end)
      end

      for from <- 0..byte_size(text)//7, size <- [1, 2, 50, 3_000, 20_000] do
        assert spans!(tree, [{from, from + size}]) == over.([{from, from + size}])
      end

      # Several at once: each span once, though many lie across two of them.
      for from <- 0..byte_size(text)//31 do
        ranges = [{from, from + 5}, {from + 6, from + 7}, {from + 9, from + 400}]
        assert spans!(tree, ranges) == over.(ranges)
      end

      assert spans!(tree, []) == []
      assert spans!(tree, [{9, 9}]) == []
      assert spans!(tree, [{byte_size(text), byte_size(text) + 10}]) == []
    end

    test "a text can be empty, or not text at all" do
      g = grammar!()
      assert spans!(parse!(g, "")) == []
      assert [{1, 2, "number"}] = spans!(parse!(g, <<"[1, ", 0xFF, 0xC3, "]">>), [{0, 3}])
    end

    test "are read by many processes at once" do
      text = rows(400)
      tree = parse!(grammar!(), text)
      whole = spans!(tree)

      1..200
      |> Task.async_stream(fn i -> {i * 50, spans!(tree, [{i * 50, i * 50 + 500}])} end)
      |> Enum.each(fn {:ok, {from, spans}} ->
        assert spans == Enum.filter(whole, fn {s, e, _} -> s < from + 500 and e > from end)
      end)
    end

    test "error?/1 says whether the text has a syntax error" do
      g = grammar!()
      refute TreeSitterWasm.error?(parse!(g, @src))
      assert TreeSitterWasm.error?(parse!(g, "[1, }"))
    end
  end

  describe "after: the tree of an earlier version" do
    test "gives the spans a parse from nothing gives, for a little of its work" do
      g = grammar!()
      text = rows(2_000)
      tree = parse!(g, text)
      before = spans!(tree)

      at = text |> :binary.match(~s("id": 1000,)) |> elem(0)

      edits = [
        # typed, deleted and replaced, in the middle and at both ends
        {at + 6, 0, "7"},
        {at + 6, 4, ""},
        {at, 8, ~s("other": [1, 2])},
        {0, 0, " "},
        {byte_size(text), 0, "\n"},
        # one byte of a character (ï to î)
        {text |> :binary.match("ï") |> elem(0) |> Kernel.+(1), 1, <<0xAE>>}
      ]

      for {from, count, added} <- edits do
        <<head::binary-size(^from), _::binary-size(^count), rest::binary>> = text
        text = head <> added <> rest
        again = parse!(g, text, after: tree)
        fresh = parse!(g, text)

        assert spans!(again) == spans!(fresh)
        assert TreeSitterWasm.work(again) * 10 < TreeSitterWasm.work(fresh)
      end

      # The tree they came from is as it was.
      assert spans!(tree) == before
    end

    test "a text with nothing in common, or the same one, is fine too" do
      g = grammar!()
      tree = parse!(g, rows(50))
      assert spans!(parse!(g, @src, after: tree)) == spans!(parse!(g, @src))
      assert spans!(parse!(g, "", after: tree)) == []
      assert spans!(parse!(g, rows(50), after: tree)) == spans!(tree)
      assert spans!(parse!(g, rows(50), after: parse!(g, ""))) == spans!(tree)
    end

    test "a tree by another grammar is left aside" do
      text = rows(500)
      tree = parse!(grammar!(), text)
      g = grammar!()
      again = parse!(g, text, after: tree)
      assert spans!(again) == spans!(tree)
      assert TreeSitterWasm.work(again) == TreeSitterWasm.work(parse!(g, text))
    end
  end

  describe "ranges: the bytes to read" do
    @mixed ~s(> {"a": 1,\n> "b": [2]}\n and {"c": 3})

    test "only they are read, and what is found keeps its place in the text" do
      g = grammar!()
      tree = parse!(g, @mixed, ranges: [{2, 11}, {13, 22}])
      refute TreeSitterWasm.error?(tree)
      assert slices(spans!(tree), @mixed) |> Enum.uniq() == [~s("a"), "1", ~s("b"), "2"]
      assert TreeSitterWasm.error?(parse!(g, @mixed))

      assert spans!(parse!(g, @mixed, ranges: [])) == []

      assert spans!(parse!(g, @mixed, ranges: [{0, byte_size(@mixed)}])) ==
               spans!(parse!(g, @mixed))
    end

    test "they can change from one version to the next" do
      g = grammar!()
      tree = parse!(g, @mixed, ranges: [{2, 11}, {13, 22}])
      again = parse!(g, @mixed, ranges: [{28, 36}], after: tree)
      assert slices(spans!(again), @mixed) |> Enum.uniq() == [~s("c"), "3"]
      assert spans!(again) == spans!(parse!(g, @mixed, ranges: [{28, 36}]))
    end

    test "out of order, overlapping or past the end they are an error" do
      g = grammar!()

      for ranges <- [[{13, 22}, {2, 11}], [{2, 11}, {10, 23}], [{11, 2}], [{0, 1_000}]] do
        assert {:error, "ranges: " <> _} = TreeSitterWasm.parse(g, @mixed, ranges: ranges)
      end

      # And the next parse has nothing of them.
      assert {:ok, [_ | _]} = TreeSitterWasm.highlight(g, @src)
    end
  end

  describe "a query of one's own" do
    test "gives its matches whole, for any bytes they touch" do
      g = grammar!()
      text = rows(50)
      tree = parse!(g, text)

      assert {:ok, query} =
               TreeSitterWasm.load_query(g, ~s|(pair key: (string) @key value: (array) @list)|)

      assert {:ok, all} = TreeSitterWasm.matches(tree, query)
      assert length(all) == 50

      for {[{key, _, "key"}, {list, list_end, "list"}] = one, i} <- Enum.with_index(all) do
        assert binary_part(text, list, list_end - list) == "[true, null]"
        # The first byte of the key, and the last of the list.
        assert {:ok, [^one]} = TreeSitterWasm.matches(tree, query, [{key, key + 1}])
        assert {:ok, [^one]} = TreeSitterWasm.matches(tree, query, [{list_end - 1, list_end}])

        if i > 0 do
          [{_, _, _}, {_, last, _}] = Enum.at(all, i - 1)
          assert {:ok, []} = TreeSitterWasm.matches(tree, query, [{last, last + 1}])
        end
      end
    end

    test "is for one grammar, and a bad one is an error" do
      g = grammar!()
      assert {:error, "query: " <> _} = TreeSitterWasm.load_query(g, "(no_such_node) @x")

      {:ok, query} = TreeSitterWasm.load_query(g, "(number) @n")
      other = parse!(grammar!(), @src)
      assert {:error, "query: " <> _} = TreeSitterWasm.matches(other, query)
      assert {:ok, [_, _]} = TreeSitterWasm.matches(parse!(g, @src), query)
    end
  end

  describe "the deadline" do
    test "holds for a query as it does for a parse" do
      g = grammar!()
      text = rows(5_000)
      tree = parse!(g, text)
      {:ok, query} = TreeSitterWasm.load_query(g, "(pair (string) @a (string) @b)")

      assert {:error, :timeout} = TreeSitterWasm.parse(g, text, timeout_ms: 0)

      assert {:error, :timeout} =
               TreeSitterWasm.parse(g, text, timeout_ms: 0, after: parse!(g, ""))

      assert {:error, :timeout} = TreeSitterWasm.spans(tree, :all, 0)
      assert {:error, :timeout} = TreeSitterWasm.matches(tree, query, :all, 0)
      assert {:error, :timeout} = TreeSitterWasm.spans(tree, [{0, byte_size(text)}], 0)

      # A few bytes are too few to stop: an answer that is there is given.
      assert {:ok, _} = TreeSitterWasm.spans(tree, [{0, 20}], 0)
    end

    # What is too much for a normal scheduler's millisecond is done on a dirty one.
    test "is the caller's, not the millisecond a small call starts with" do
      text = String.duplicate("[", 2_000)
      g = grammar!()
      tree = parse!(g, text)
      assert {:ok, spans} = TreeSitterWasm.spans(tree, [{0, 2_000}])
      assert spans == spans!(tree)
    end

    test "counts the wait for the grammar's parser, which parses one text at a time" do
      g = grammar!()
      text = rows(60_000)
      busy = Task.async(fn -> TreeSitterWasm.parse(g, text) end)

      waited =
        Stream.repeatedly(fn -> TreeSitterWasm.parse(g, "[1]", timeout_ms: 1) end)
        |> Enum.find(&(&1 == {:error, :timeout} or Task.yield(busy, 0) != nil))

      assert waited == {:error, :timeout}
      # One that can wait gets its turn.
      assert {:ok, _} = TreeSitterWasm.parse(g, "[1]")
    end
  end
end
