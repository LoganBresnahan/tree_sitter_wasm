defmodule TreeSitterWasmTest do
  use ExUnit.Case, async: true

  # Frozen fixtures: portable grammars built once by `tree-sitter build --wasm`
  # (wasi-sdk) + JSON's highlights query. Pinned so the test is self-contained and
  # deterministic.
  @wasm File.read!(Path.join(__DIR__, "fixtures/tree-sitter-json.wasm"))
  @scm File.read!(Path.join(__DIR__, "fixtures/json-highlights.scm"))
  @markdown File.read!(Path.join(__DIR__, "fixtures/tree-sitter-markdown_inline.wasm"))
  @src ~s({"greet": "hi\\n", "n": 42, "arr": [true, null, 3.14]})

  defp grammar!(scm \\ @scm) do
    assert {:ok, g} = TreeSitterWasm.load_grammar(@wasm, "json", scm)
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

  test "load_grammar reports a name that no grammar can have as an error too" do
    assert {:error, "load_language" <> _} = TreeSitterWasm.load_grammar(@wasm, "js\0n", @scm)
  end

  # Each of these ran out of a dirty scheduler's stack (320 KB), and that was the end of the VM.
  describe "nested thousands deep" do
    test "a text is read, and one that is given up on does no harm either" do
      {:ok, g} = TreeSitterWasm.load_grammar(@markdown, "markdown_inline", "(inline) @all")
      deep = String.duplicate("[a](", 30_000)
      assert {:error, :timeout} = TreeSitterWasm.parse(g, deep, timeout_ms: 5)
      assert TreeSitterWasm.highlight(g, deep) == {:ok, [{0, 120_000, "all"}]}
    end

    test "a query is an error like any other" do
      assert {:error, "query: " <> _} =
               TreeSitterWasm.load_query(grammar!(), String.duplicate("(", 20_000))

      assert {:error, "query: " <> _} =
               TreeSitterWasm.load_grammar(@wasm, "json", String.duplicate("(", 20_000))
    end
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

    test "nor is one given for bytes beside it, when its match touches them" do
      g = grammar!("(array [(number) (string)]* @item)")
      tree = parse!(g, ~s([1, 2, 1, "a", 1]))
      assert spans!(tree) == [{1, 2, "item"}]
      assert spans!(tree, [{0, 1}]) == []
      assert spans!(tree, [{0, 1}, {1, 20}]) == [{1, 2, "item"}]
    end

    test "come as they start, the wider first, then the outer, then by their pattern" do
      order = fn scm, text ->
        for {_, _, name} <- spans!(parse!(grammar!(scm), text)), do: name
      end

      assert order.("(string) @key\n(pair) @pair", ~s({"a": 1})) == ["pair", "key"]

      # The pair is whole only once its value is read, the string before that.
      scm = "(pair (string) @key (number) @value)\n(string) @string"
      assert order.(scm, ~s({"a": 1})) == ["key", "string", "value"]

      # All three of the same two bytes.
      assert order.("(number) @b\n(number) @a\n(document) @all", "12") == ["all", "b", "a"]
    end

    test "one of no bytes is left out: the parser's own, for what is missing" do
      g = grammar!(~S|["[" "]"] @bracket|)
      {:ok, query} = TreeSitterWasm.load_query(g, ~S|"]" @close|)
      tree = parse!(g, "[1 ")
      assert TreeSitterWasm.matches(tree, query) == {:ok, [[{2, 2, "close"}]]}
      assert spans!(tree) == [{0, 1, "bracket"}]
    end

    test "a match can have thousands" do
      g = grammar!("((comment)+ @c)")
      comments = String.duplicate("//a\n", 5_000)
      assert {:ok, spans} = TreeSitterWasm.highlight(g, "[" <> comments <> "1]")
      assert length(spans) == 5_000
    end

    test "asked for over no bytes there are none" do
      g = grammar!("(array) @all")
      {:ok, query} = TreeSitterWasm.load_query(g, "(array) @all")
      tree = parse!(g, "[1]")
      assert TreeSitterWasm.matches(tree, query, [{0, 1}]) == {:ok, [[{0, 3, "all"}]]}

      for none <- [[], [{0, 0}], [{1, 1}], [{3, 9}]] do
        assert spans!(tree, none) == []
        assert TreeSitterWasm.matches(tree, query, none) == {:ok, []}
      end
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

    # "12" read as far as the 1, and then all of it: one number, though the 1 is as it was.
    test "what is found then is what a parse from nothing finds" do
      g = grammar!()

      for text <- ["12", "1 2", "[1,2]", "123", ~s("ab"), ~s([12,"a"])] do
        size = byte_size(text)
        some = for from <- 0..(size - 1), to <- (from + 1)..size, do: [{from, to}]
        two = for [{a, b}] <- some, [{c, d}] <- some, b <= c, do: [{a, b}, {c, d}]
        fresh = Map.new(some ++ two, &{&1, parse!(g, text, ranges: &1)})

        for {before, tree} <- fresh, {now, want} <- fresh, before != now do
          again = parse!(g, text, ranges: now, after: tree)
          assert {text, before, now, spans!(again)} == {text, before, now, spans!(want)}
        end
      end
    end

    test "two that touch are one" do
      g = grammar!()
      assert spans!(parse!(g, "[12]", ranges: [{0, 2}, {2, 2}, {2, 4}])) == [{1, 3, "number"}]
    end

    test "out of order, overlapping or past the end they are an error" do
      g = grammar!()
      {:ok, query} = TreeSitterWasm.load_query(g, "(number) @n")
      tree = parse!(g, @mixed)

      for ranges <- [[{13, 22}, {2, 11}], [{2, 11}, {10, 23}], [{11, 2}], [{0, 1_000}]] do
        assert {:error, "ranges: " <> _} = TreeSitterWasm.parse(g, @mixed, ranges: ranges)

        # To ask past a text's end is fine.
        if ranges != [{0, 1_000}] do
          assert {:error, "ranges: " <> _} = TreeSitterWasm.spans(tree, ranges)
          assert {:error, "ranges: " <> _} = TreeSitterWasm.matches(tree, query, ranges)
        end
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
      assert {:error, :timeout} = TreeSitterWasm.parse(g, "1", timeout_ms: 0)

      assert {:error, :timeout} =
               TreeSitterWasm.parse(g, text, timeout_ms: 0, after: parse!(g, ""))

      assert {:error, :timeout} = TreeSitterWasm.spans(tree, :all, 0)
      assert {:error, :timeout} = TreeSitterWasm.matches(tree, query, :all, 0)
      assert {:error, :timeout} = TreeSitterWasm.spans(tree, [{0, byte_size(text)}], 0)

      # However little there is to do, or between however many ranges it is.
      assert {:error, :timeout} = TreeSitterWasm.spans(tree, [{0, 20}], 0)
      each = for at <- 0..10_000, do: {at, at + 1}
      assert {:error, :timeout} = TreeSitterWasm.spans(tree, each, 0)
      assert {:error, :timeout} = TreeSitterWasm.matches(tree, query, each, 0)
    end

    # It takes what it was given then, not what all of it would. The array in the second may still
    # be a match until the text's end: every number waited for that, with no look at the clock.
    test "holds where nothing is found, and where a match begun earlier is still open" do
      for scm <- ["(null) @none", "((array) @a . (null))\n(number) @n"] do
        tree = parse!(grammar!(scm), "[" <> String.duplicate("1,", 300_000) <> "1]")
        assert {:error, :timeout} = TreeSitterWasm.spans(tree, :all, 1)
        assert least(tree, 1) * 4 < least(tree, 60_000)
      end
    end

    # tree-sitter looks at the clock every hundred steps, but not at one that ends a match. An
    # array in an array takes five, so from one start in five it would never look.
    test "holds where every look at the clock would fall on a match" do
      g = grammar!("(array) @a")

      for before <- 0..4 do
        [open, close] = for bracket <- ["[", "]"], do: String.duplicate(bracket, 60_000)
        tree = parse!(g, "[" <> String.duplicate("null,", before) <> open <> close <> "]")
        assert {:error, :timeout} = TreeSitterWasm.spans(tree, :all, 1)
        assert least(tree, 1) * 4 < least(tree, 60_000)
      end
    end

    # How long every span of it takes within `limit`, at the least of a few times.
    defp least(tree, limit) do
      look = fn -> TreeSitterWasm.spans(tree, :all, limit) end
      Enum.min(for _ <- 1..5, do: elem(:timer.tc(look), 0))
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
