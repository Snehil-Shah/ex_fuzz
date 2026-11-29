defmodule ExFuzz.InstrumentTest do
  use ExUnit.Case, async: false

  import ExFuzz.TestHelpers

  alias ExFuzz.{Engine, Instrument}

  # Instrument and load `modules` over a fresh engine.
  defp instrument!(modules) do
    {:ok, %{binaries: binaries, probes: probes}} = Instrument.instrument(modules)
    engine(map_len: probes)
    restore_on_exit(modules)
    :ok = Instrument.load(binaries)
    probes
  end

  # Ids of the probes that fired.
  defp hits(probes), do: for(id <- 0..(probes - 1), Engine.coverage_get(id) > 0, do: id)

  # Line where `SampleDep.Crasher.crash/0` raised, from its stack trace.
  defp crash_line do
    SampleDep.Crasher.crash()
  rescue
    _ ->
      [{SampleDep.Crasher, :crash, 0, location} | _] = __STACKTRACE__
      location[:line]
  end

  test "compiles modules into loadable binaries and counts their probes" do
    assert {:ok, %{binaries: [{SampleDep.Classifier, file, binary}], probes: 3}} =
             Instrument.instrument([SampleDep.Classifier])

    assert is_binary(binary)
    assert List.to_string(file) =~ "Elixir.SampleDep.Classifier.beam"
  end

  test "loaded modules behave as before, and each branch fires its own probe" do
    probes = instrument!([SampleDep.Classifier])

    assert SampleDep.Classifier.classify(50) == :big
    big = hits(probes)
    engine(map_len: probes)
    assert SampleDep.Classifier.classify(1) == :small
    small = hits(probes)

    assert [entry, big_branch] = big
    assert [^entry, small_branch] = small
    assert big_branch != small_branch
  end

  test "every kind of clause fires its own probe" do
    probes = instrument!([SampleDep.Branches])

    # Probing must not change result.
    paths = [
      {fn -> SampleDep.Branches.head(1) end, :one},
      {fn -> SampleDep.Branches.head(2) end, :other},
      {fn -> SampleDep.Branches.anon(1) end, :one},
      {fn -> SampleDep.Branches.anon(2) end, :other},
      {fn -> SampleDep.Branches.recv({:ping, 1}) end, :pong},
      {fn -> SampleDep.Branches.recv(:other) end, :other},
      {fn -> SampleDep.Branches.rescued(:fine) end, :fine},
      {fn -> SampleDep.Branches.rescued(:boom) end, :rescued}
    ]

    hit_sets =
      for {path, result} <- paths do
        engine(map_len: probes)
        assert path.() == result
        hits(probes)
      end

    assert Enum.uniq(hit_sets) == hit_sets, "each path reaches a distinct set of probes"
  end

  test "numbers probes across modules without overlap" do
    {:ok, %{probes: classifier}} = Instrument.instrument([SampleDep.Classifier])
    {:ok, %{probes: shadow}} = Instrument.instrument([SampleDep.Shadow])
    total = instrument!([SampleDep.Classifier, SampleDep.Shadow])

    assert total == classifier + shadow

    SampleDep.Shadow.call(:anything)
    assert hits(total) != []
    assert Enum.all?(hits(total), &(&1 >= classifier)), "Shadow's probes come after Classifier's"
  end

  test "collects the literal tokens" do
    assert {:ok, %{tokens: tokens}} = Instrument.instrument([SampleDep.Literals])

    assert tokens == [
             "MAGIC",
             <<0xCAFEBABE::32>>,
             <<0xDEADBEEF::32-little>>,
             "END",
             "GET ",
             "exact",
             "a literal longer than thirty-two",
             <<0x12345678::32>>,
             <<0x12345678::32-little>>,
             "BODY",
             "PREFIX",
             <<70_000::32>>,
             <<70_000::32-little>>,
             <<70_001::32>>,
             <<70_001::32-little>>,
             "type",
             "kind",
             "outer",
             "CASE"
           ]
  end

  test "stack traces still point at the original source lines" do
    original = crash_line()
    instrument!([SampleDep.Crasher])
    assert crash_line() == original
  end

  test "gives each comparison in a body its own site" do
    assert {:ok, %{cmp_sites: 8}} = Instrument.instrument([SampleDep.Comparisons])
    instrument!([SampleDep.Comparisons])

    assert SampleDep.Comparisons.equal(1, 1.0)
    refute SampleDep.Comparisons.strict(1, 1.0)
    assert SampleDep.Comparisons.different(:a, :b)
    assert SampleDep.Comparisons.ordered(1, 2) == {true, false}
    assert SampleDep.Comparisons.literal("literal")
    assert SampleDep.Comparisons.filter([0, 1, 2, 3]) == [2, 3]
    refute SampleDep.Comparisons.constants()

    refute SampleDep.Comparisons.in_order(self())
    assert {:messages, [:left, :right]} = Process.info(self(), :messages)
  end

  test "leaves __info__/1 unprobed" do
    probes = instrument!([SampleDep.Classifier])
    SampleDep.Classifier.__info__(:functions)
    assert hits(probes) == []
  end

  test "a module shadowing an auto-imported BIF still calls its own function" do
    instrument!([SampleDep.Shadow])
    assert SampleDep.Shadow.call(:anything) == :mine
  end

  @tag :tmp_dir
  test "preserves compile options given outside the source, like export_all", %{tmp_dir: dir} do
    # `export_all` passed as a compiler option is recorded in the .beam, not in its abstract code.
    source = Path.join(dir, "instrument_export_all.erl")
    File.write!(source, "-module(instrument_export_all).\nhidden() -> secret.\n")

    {:ok, module, binary} =
      :compile.file(String.to_charlist(source), [:binary, :debug_info, :export_all])

    File.write!(Path.join(dir, "#{module}.beam"), binary)
    Code.prepend_path(dir)

    on_exit(fn ->
      :code.purge(module)
      :code.delete(module)
      :code.purge(module)
      Code.delete_path(dir)
    end)

    {:ok, %{binaries: binaries, probes: probes}} = Instrument.instrument([module])
    engine(map_len: probes)
    :ok = Instrument.load(binaries)

    assert module.hidden() == :secret
  end

  test "fails for a module with no object code" do
    assert Instrument.instrument([ExFuzz.NoSuchModule]) ==
             {:error, {:no_object_code, ExFuzz.NoSuchModule}}
  end

  @tag :tmp_dir
  test "fails for a module compiled without debug info", %{tmp_dir: dir} do
    # `mix test` compiles with `debug_info: false`, so this module has no abstract code.
    [{module, binary}] =
      Code.compile_string("defmodule ExFuzz.InstrumentTest.NoDebug do\n def f, do: :ok\nend")

    File.write!(Path.join(dir, "#{module}.beam"), binary)
    Code.prepend_path(dir)
    on_exit(fn -> Code.delete_path(dir) end)

    assert Instrument.instrument([module]) == {:error, {:no_debug_info, module}}
  end

  # The VM also logs the refusal.
  @tag :capture_log
  test "load reports a module the VM refuses to load" do
    compiled = [{SampleDep.Classifier, ~c"classifier.beam", "not a BEAM file"}]
    assert Instrument.load(compiled) == {:error, {SampleDep.Classifier, :badfile}}
  end
end
