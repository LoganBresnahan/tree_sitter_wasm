defmodule TreeSitterWasmTest do
  use ExUnit.Case, async: true

  # Frozen fixtures: portable grammars built once by `tree-sitter build --wasm`
  # (wasi-sdk) + JSON's highlights query. Pinned so the test is self-contained and
  # deterministic. `sums` is the library's own, for what JSON doesn't have.
  @wasm File.read!(Path.join(__DIR__, "fixtures/tree-sitter-json.wasm"))
  @scm File.read!(Path.join(__DIR__, "fixtures/json-highlights.scm"))
  @markdown File.read!(Path.join(__DIR__, "fixtures/tree-sitter-markdown_inline.wasm"))
  @sums File.read!(Path.join(__DIR__, "fixtures/sums/parser.wasm"))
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

  test "a tiny parse comfortably beats a generous limit" do
    assert {:ok, spans} = TreeSitterWasm.highlight(grammar!(), @src, 5_000)
    assert spans != []
  end

  test "a large parse past its limit is cancelled as {:error, :timeout}" do
    # Big enough that tree-sitter's progress callback fires mid-parse; the limit
    # then cancels it rather than crashing.
    big = "[" <> Enum.map_join(1..200_000, ",", fn _ -> "0" end) <> "]"
    assert {:error, :timeout} = TreeSitterWasm.highlight(grammar!(), big, 1)
  end

  test "a grammar stays correct after a cancelled parse (the cached parser is reset)" do
    # Regression: a cancelled parse leaves the cached parser halted mid-document;
    # without a reset the *next* parse on the same handle resumes and corrupts.
    g = grammar!()
    big = "[" <> Enum.map_join(1..1_000_000, ",", fn _ -> "0" end) <> "]"
    # Time for some of it, where with none the parser isn't asked.
    assert {:error, :timeout} = TreeSitterWasm.parse(g, big, timeout_ms: 10)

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

    # tree-sitter's last step copied all it had read once for each way the text could be read, with
    # no look at the clock: 7 s and 1.2 GB for this one. Our copy of it takes 64 ways at most.
    test "a text that can be read in thousands of ways is read" do
      {:ok, g} = TreeSitterWasm.load_grammar(@markdown, "markdown_inline", "(inline) @all")
      open = String.duplicate("_a _", 4_096)
      assert {:ok, tree} = TreeSitterWasm.parse(g, open, timeout_ms: 2_000)
      assert spans!(tree) == [{0, 16_384, "all"}]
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

  defp sums!(scm) do
    assert {:ok, g} = TreeSitterWasm.load_grammar(@sums, "sums", scm)
    g
  end

  # A text of `n` sums, each inside the next: they all begin where the first number does.
  defp chain(n), do: "1" <> String.duplicate("+1", n)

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

    test "one over several of the ranges is given once, if it is near any of them" do
      g = grammar!("(array) @a (number) @n")
      nested = String.duplicate("[", 100) <> "1" <> String.duplicate("]", 100)
      tree = parse!(g, "[#{nested}, [2, 3]]")
      given = [{0, 211, "a"}, {204, 210, "a"}, {205, 206, "n"}, {208, 209, "n"}]
      assert spans!(tree, [{205, 206}, {208, 209}]) == given

      # The first of these is a hundred arrays further down, too far for the outermost.
      deep = spans!(tree, [{101, 102}])
      assert hd(given) not in deep
      assert spans!(tree, [{101, 102}, {205, 206}, {208, 209}]) -- deep == given
    end

    test "bytes with nothing at them have what lies around them, not what comes next" do
      tree = parse!(sums!("(sum) @sum"), "1+(   " <> chain(100) <> ")")
      assert spans!(tree, [{4, 5}]) == [{0, 208, "sum"}]
    end

    test "of nodes around the same bytes the innermost 64 are looked in, and the nearest of each kind further out" do
      g = grammar!("(object) @object (pair) @pair (array) @array (number) @number")
      nested = String.duplicate("[", 100) <> "1" <> String.duplicate("]", 100)
      tree = parse!(g, ~s({"k":) <> nested <> "}")
      arrays = for at <- 41..104, do: {at, 211 - at, "array"}

      assert spans!(tree, [{105, 106}]) ==
               [{0, 207, "object"}, {1, 206, "pair"}] ++ arrays ++ [{105, 106, "number"}]

      assert length(spans!(tree)) == 103
    end

    test "nor is more looked in at the start of a long chain, after what comes before it" do
      g = sums!("(sum) @sum (sum (number) @added . ) (number) @number")
      # Sum `n` is the bytes 2 to 2n + 3.
      tree = parse!(g, "7 " <> chain(100))
      sums = fn many -> for n <- many..1//-1, do: {2, 2 * n + 3, "sum"} end
      numbers = [{0, 1, "number"}, {2, 3, "number"}, {4, 5, "added"}, {4, 5, "number"}]
      given = fn many -> Enum.sort_by(numbers ++ sums.(many), fn {s, e, _} -> {s, -e} end) end

      # Sum 2 is the first that goes on past byte 6.
      assert spans!(tree, [{0, 6}]) == given.(2 + 64)
      assert Enum.filter(spans!(tree), fn {s, _, _} -> s < 6 end) == given.(100)

      # Each match is given once, and none for a chain that begins after the bytes.
      {:ok, query} = TreeSitterWasm.load_query(g, "(numbers) @all (sum) @sum")
      {:ok, found} = TreeSitterWasm.matches(tree, query, [{0, 6}])
      assert Enum.sort(found) == Enum.sort([[{0, 203, "all"}] | Enum.map(sums.(66), &[&1])])
      apart = parse!(g, "7    " <> chain(100))
      assert TreeSitterWasm.matches(apart, query, [{0, 3}]) == {:ok, [[{0, 206, "all"}]]}

      # A short one is looked in from the top.
      tree = parse!(g, "7 " <> chain(60))
      assert spans!(tree, [{0, 6}]) == given.(60)
    end

    # Each array, and each sum, may be a match until it ends. Begun at the root, the query carried
    # thousands of them to the bytes asked about, and looked at them all at every step: seconds.
    test "of a few bytes take no longer for lying deep, or at the start of a long chain" do
      g = grammar!("((array) @a . (null)) (number) @n")
      tree = parse!(g, String.duplicate("[", 20_000) <> "1" <> String.duplicate("]", 20_000))

      assert TreeSitterWasm.spans(tree, [{20_000, 20_001}], 1_000) ==
               {:ok, [{20_000, 20_001, "n"}]}

      g = sums!("(sum (sum) (number) @added)")
      tree = parse!(g, "7 " <> chain(100_000))

      for from <- [0, 2, 100_000] do
        assert {:ok, [_ | _]} = TreeSitterWasm.spans(tree, [{from, from + 20}], 1_000)
      end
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

  describe "the limit" do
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

    # It would only say so later: on a busy machine by some milliseconds.
    test "that is over starts no thread" do
      g = grammar!()
      tree = parse!(g, rows(1_000))
      {:ok, query} = TreeSitterWasm.load_query(g, "(number) @n")
      assert answers(fn -> TreeSitterWasm.spans(tree, :all) end) == 1
      assert answers(fn -> TreeSitterWasm.spans(tree, :all, 0) end) == 0
      assert answers(fn -> TreeSitterWasm.matches(tree, query, :all, 0) end) == 0
    end

    # How many answers came from a thread while `fun` ran: each is a message to this process.
    defp answers(fun) do
      test = self()
      counter = spawn_link(fn -> count(0) end)
      1 = :erlang.trace(test, true, [:receive, {:tracer, counter}])
      fun.()
      1 = :erlang.trace(test, false, [:receive])
      delivered = :erlang.trace_delivered(test)
      assert_receive {:trace_delivered, ^test, ^delivered}
      send(counter, {:count, test})
      assert_receive {:count, n}
      n
    end

    defp count(n) do
      receive do
        {:trace, _, :receive, {reference, _}} when is_reference(reference) -> count(n + 1)
        {:trace, _, :receive, _} -> count(n)
        {:count, from} -> send(from, {:count, n})
      end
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

    # What is too much for a normal scheduler's millisecond is done on a thread.
    test "is the caller's, not the millisecond a small call starts with" do
      text = String.duplicate("[", 2_000)
      g = grammar!()
      tree = parse!(g, text)
      assert {:ok, spans} = TreeSitterWasm.spans(tree, [{0, 2_000}])
      assert spans == spans!(tree)
    end

    test "is apart from the wait for the grammar's parser, which parses one text at a time" do
      g = grammar!()
      # All errors, which the parser goes back and forth over: it would take a minute.
      long = String.duplicate(":{", 64_000)
      busy = Task.async(fn -> TreeSitterWasm.parse(g, long, timeout_ms: 300) end)
      short = fn wait -> TreeSitterWasm.parse(g, "[1]", wait_ms: wait) end
      tries = Stream.repeatedly(fn -> short.(0) end)

      busy? = &(&1 == {:error, :busy} or not Process.alive?(busy.pid))
      assert Enum.find(tries, busy?) == {:error, :busy}
      assert short.(1) == {:error, :busy}

      # Told of no limit to the wait it gets its turn, and then has all of its own time, which it
      # looks at.
      assert {:ok, tree} = TreeSitterWasm.parse(g, rows(100), timeout_ms: 100)
      assert TreeSitterWasm.work(tree) > 0
      assert Task.await(busy, :infinity) == {:error, :timeout}

      # One that nobody is before needn't wait.
      assert {:ok, _} = short.(0)
      assert {:ok, _} = TreeSitterWasm.parse(g, rows(1_000), wait_ms: 0)
    end
  end

  # On a dirty scheduler, of which there is one for each core, it kept the other calls waiting, and
  # whatever else the VM has for those.
  describe "a call that takes long" do
    test "is waited for as a message is, with every scheduler free" do
      g = grammar!()
      text = rows(60_000)
      tree = parse!(g, text)
      {:ok, query} = TreeSitterWasm.load_query(g, "(pair) @pair")
      scm = String.duplicate("(pair key: (string) @a value: (array (number) @b))\n", 500)
      # Few bytes, so these two are tried on the scheduler, for a millisecond: each array may be a
      # match, and the parser goes back and forth over a text that is all errors.
      nest = String.duplicate("[", 4_000) <> String.duplicate("]", 4_000)
      slow = parse!(grammar!("((array) @a . (null))"), nest)
      errors = String.duplicate(":{", 1_000)

      for call <- [
            fn -> TreeSitterWasm.spans(slow) end,
            fn -> TreeSitterWasm.parse(g, errors) end,
            fn -> TreeSitterWasm.load_grammar(@markdown, "markdown_inline", "(inline) @all") end,
            fn -> TreeSitterWasm.load_query(g, scm) end,
            fn -> TreeSitterWasm.parse(g, text) end,
            fn -> TreeSitterWasm.parse(g, text <> " ", after: tree) end,
            fn -> TreeSitterWasm.spans(tree) end,
            fn -> TreeSitterWasm.matches(tree, query) end
          ] do
        caller = calling(call)
        assert waits?(caller)
        assert_receive {^caller, {:ok, _}}, 60_000
      end
    end

    test "nor does one that waits for the grammar's parser hold any" do
      g = grammar!()
      text = rows(60_000)
      reader = calling(fn -> TreeSitterWasm.parse(g, text) end)

      # One that comes before the reader has the parser needn't wait.
      small = fn -> waits?(calling(fn -> TreeSitterWasm.parse(g, "[1]") end)) end
      assert small |> Stream.repeatedly() |> Enum.find(&(&1 or not Process.alive?(reader)))
    end

    # What is done on the caller's scheduler counts as Elixir's work there does, where a millisecond
    # is 4,000 reductions.
    test "takes no time of the caller's, and a short one counts for what it takes" do
      g = grammar!("(number) @none")
      [short, long] = for n <- [3_000, 300_000], do: "[" <> String.duplicate("null,", n) <> "0]"
      [short, long] = for text <- [short, long], do: parse!(g, text)
      assert {{:ok, [_]}, some} = counted(fn -> TreeSitterWasm.spans(short) end)
      assert some > 400
      assert {{:ok, [_]}, few} = counted(fn -> TreeSitterWasm.spans(long) end)
      assert few < 400
    end

    test "nor does a short one that finds the parser taken" do
      g = grammar!()
      text = rows(60_000)
      reader = calling(fn -> TreeSitterWasm.parse(g, text) end)
      small = fn -> counted(fn -> TreeSitterWasm.parse(g, "[1]", wait_ms: 5) end) end

      # Only one that had no turn in its time is sure to have found it taken.
      turned_away = &match?({{:error, :busy}, few} when few < 400, &1)
      tries = Stream.repeatedly(small)
      assert turned_away.(Enum.find(tries, &(turned_away.(&1) or not Process.alive?(reader))))
    end

    test "takes nothing but its answer from the caller's messages" do
      before = {make_ref(), {:ok, :another}}
      send(self(), before)
      assert {:ok, [_ | _]} = TreeSitterWasm.highlight(grammar!(), rows(5_000))
      assert Process.info(self(), :messages) == {:messages, [before]}
    end

    test "does no harm when its caller is gone" do
      g = grammar!()
      text = rows(60_000)
      caller = calling(fn -> TreeSitterWasm.parse(g, text) end)
      assert waits?(caller)
      Process.exit(caller, :kill)
      assert {:ok, [{1, 2, "number"}]} = TreeSitterWasm.highlight(g, "[1]")
    end

    # What `call` gives, and how many reductions it counted for.
    defp counted(call) do
      {:reductions, before} = Process.info(self(), :reductions)
      given = call.()
      {:reductions, now} = Process.info(self(), :reductions)
      {given, now - before}
    end

    # A process that sends what `call` gives.
    defp calling(call) do
      test = self()
      spawn(fn -> send(test, {self(), call.()}) end)
    end

    # Whether it is seen to wait for a message before it ends: on a scheduler of either kind it is
    # running.
    defp waits?(caller) do
      case Process.info(caller, :status) do
        {:status, :waiting} -> true
        {:status, _} -> waits?(caller)
        nil -> false
      end
    end
  end
end
