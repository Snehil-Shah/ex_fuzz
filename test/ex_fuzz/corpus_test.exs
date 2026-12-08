defmodule ExFuzz.CorpusTest do
  use ExUnit.Case, async: true

  alias ExFuzz.{Config, Corpus}

  # Clear test artifacts.
  setup %{test: test} do
    on_exit(fn ->
      for key <- [:corpus_dir, :cache_dir] do
        File.rm_rf!(Path.join([Config.get(key), inspect(__MODULE__), name(test)]))
      end
    end)
  end

  defp name(test), do: test |> Atom.to_string() |> String.replace(~r/[^A-Za-z0-9]+/, "_")

  test "saves an input to the corpus", %{test: test} do
    path = Corpus.save(__MODULE__, test, ["input"])

    assert Path.dirname(path) ==
             Path.join([Config.get(:corpus_dir), "ExFuzz.CorpusTest", name(test)])

    assert Corpus.load(__MODULE__, test) == [{path, ["input"]}]
  end

  test "names a test's directory after its name" do
    path = Corpus.save(__MODULE__, :"fuzz in a describe parses JSON!", ["input"])
    on_exit(fn -> File.rm_rf!(Path.dirname(path)) end)
    assert path |> Path.dirname() |> Path.basename() == "in_a_describe_parses_JSON"
  end

  test "names an input by its content, so saving it twice keeps one file", %{test: test} do
    path = Corpus.save(__MODULE__, test, ["input"])
    assert Corpus.save(__MODULE__, test, ["input"]) == path
    assert Path.basename(path) == "c1c994cd36f0dbfb"
    assert Corpus.load(__MODULE__, test) == [{path, ["input"]}]
  end

  test "writes an input as a version line and an escaped string literal", %{test: test} do
    input = ~S(a"\#{x}) <> "\n\r\t" <> <<0, 194, 150, 255>>
    path = Corpus.save(__MODULE__, test, [input])

    assert File.read!(path) == ~S(ex_fuzz v1
"a\"\\\#{x}\n\r\t\x00\xC2\x96\xFF"
)

    assert Corpus.load(__MODULE__, test) == [{path, [input]}]
  end

  test "writes other values as their literals", %{test: test} do
    values = [31_337, -5, 1.5, -2.0e-10, true, false]
    path = Corpus.save(__MODULE__, test, values)
    assert File.read!(path) == "ex_fuzz v1\n31337\n-5\n1.5\n-2.0e-10\ntrue\nfalse\n"
    assert Corpus.load(__MODULE__, test) == [{path, values}]
  end

  test "writes nested values as their literals", %{test: test} do
    inputs = [
      [1, "a", nil],
      {:ok, -2.5},
      {1, 2, 3},
      %{"k" => [true, false], :atom => Date},
      []
    ]

    path = Corpus.save(__MODULE__, test, inputs)

    assert File.read!(path) == """
           ex_fuzz v1
           [1, "a", nil]
           {:ok, -2.5}
           {1, 2, 3}
           %{:atom => :"Elixir.Date", "k" => [true, false]}
           []
           """

    assert Corpus.load(__MODULE__, test) == [{path, inputs}]
  end

  test "writes one literal per input, on its own line", %{test: test} do
    path = Corpus.save(__MODULE__, test, ["left", "right"])
    assert File.read!(path) == ~s(ex_fuzz v1\n"left"\n"right"\n)
    assert Corpus.load(__MODULE__, test) == [{path, ["left", "right"]}]
  end

  test "reads files with Windows line endings", %{test: test} do
    path = Corpus.save(__MODULE__, test, ["input"])
    File.write!(path, String.replace(File.read!(path), "\n", "\r\n"))
    assert Corpus.load(__MODULE__, test) == [{path, ["input"]}]
  end

  test "refuses loading a file with broken encoding", %{test: test} do
    path = Corpus.save(__MODULE__, test, ["input"])

    for contents <- [
          "input",
          ~s(ex_fuzz v2\n"input"\n),
          ~s(ex_fuzz v1\ninput\n),
          ~s(ex_fuzz v1\n:ex_fuzz_no_such_atom\n),
          ~s(ex_fuzz v1\n[1 | 2]\n),
          ~s(ex_fuzz v1\n1 + 1\n),
          ~s(ex_fuzz v1\nSystem.halt\(\)\n)
        ] do
      File.write!(path, contents)
      message = "invalid corpus file: #{path}"
      assert_raise RuntimeError, message, fn -> Corpus.load(__MODULE__, test) end
    end
  end

  test "skips cache files it can't read", %{test: test} do
    path = Corpus.save_cache(__MODULE__, test, ["kept"])
    broken = Path.join(Path.dirname(path), "broken")
    File.write!(broken, ~s(ex_fuzz v1\ninput\n))

    assert Corpus.load_cache(__MODULE__, test) == [{path, ["kept"]}]
  end

  test "loads every input, sorted by file name", %{test: test} do
    saved = for input <- ["a", "b", "c"], do: {Corpus.save(__MODULE__, test, [input]), [input]}
    assert Corpus.load(__MODULE__, test) == Enum.sort(saved)
  end

  test "loads nothing for a test with no saved inputs", %{test: test} do
    assert Corpus.load(__MODULE__, test) == []
    assert Corpus.load_cache(__MODULE__, test) == []
  end

  test "keeps the corpus and the cache apart", %{test: test} do
    found = Corpus.save(__MODULE__, test, ["found"])
    path = Corpus.save_cache(__MODULE__, test, ["generated"])

    assert Path.dirname(path) ==
             Path.join([Config.get(:cache_dir), "ExFuzz.CorpusTest", name(test)])

    assert Corpus.load(__MODULE__, test) == [{found, ["found"]}]
    assert Corpus.load_cache(__MODULE__, test) == [{path, ["generated"]}]
  end
end
