defmodule ExFuzz.InstrumentTest do
  use ExUnit.Case, async: false

  import ExFuzz.TestHelpers

  alias ExFuzz.{Engine, Instrument}

  # Instrument and load `modules` over a fresh engine.
  defp instrument!(modules) do
    {:ok, %{binaries: binaries, coverage_probes: probes}} = Instrument.instrument(modules)
    engine(coverage_probes: probes)
    restore_on_exit(modules)
    :ok = Instrument.load(binaries)
    probes
  end

  defp erlang_fixture(name), do: Path.expand("../fixtures/erlang/#{name}", __DIR__)

  # Compile the Erlang module in `source` with debug info into `dir`.
  defp erlang_module!(dir, source, options \\ []) do
    {:ok, module, binary} =
      :compile.file(String.to_charlist(source), [:binary, :debug_info | options])

    File.write!(Path.join(dir, "#{module}.beam"), binary)
    Code.prepend_path(dir)

    on_exit(fn ->
      :code.purge(module)
      :code.delete(module)
      :code.purge(module)
      Code.delete_path(dir)
    end)

    module
  end

  # Ids of the coverage probes that fired.
  defp hits(probes), do: for(id <- 0..(probes - 1), Engine.coverage_get(id) > 0, do: id)

  # Line where `SampleDep.Crasher.crash/0` raised, from its stack trace.
  defp crash_line do
    SampleDep.Crasher.crash()
  rescue
    _ ->
      [{SampleDep.Crasher, :crash, 0, location} | _] = __STACKTRACE__
      location[:line]
  end

  test "compiles modules into loadable binaries and counts their coverage probes" do
    assert {:ok, %{binaries: [{SampleDep.Classifier, file, binary}], coverage_probes: 3}} =
             Instrument.instrument([SampleDep.Classifier])

    assert is_binary(binary)
    assert List.to_string(file) =~ "Elixir.SampleDep.Classifier.beam"
  end

  test "loaded modules behave as before, and each branch fires its own probe" do
    probes = instrument!([SampleDep.Classifier])

    assert SampleDep.Classifier.classify(50) == :big
    big = hits(probes)
    engine(coverage_probes: probes)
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
        engine(coverage_probes: probes)
        assert path.() == result
        hits(probes)
      end

    assert Enum.uniq(hit_sets) == hit_sets, "each path reaches a distinct set of probes"
  end

  test "numbers coverage probes across modules without overlap" do
    {:ok, %{coverage_probes: classifier}} = Instrument.instrument([SampleDep.Classifier])
    {:ok, %{coverage_probes: shadow}} = Instrument.instrument([SampleDep.Shadow])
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
             <<0.75::float>>,
             <<0.75::float-little>>,
             "type",
             "kind",
             "outer",
             <<0xFEEDFACE::32>>,
             <<0xFEEDFACE::32-little>>,
             <<-70_000::32>>,
             <<-70_000::32-little>>,
             <<-70_000::64>>,
             <<-70_000::64-little>>,
             <<2.25::float>>,
             <<2.25::float-little>>,
             "CASE"
           ]
  end

  test "stack traces still point at the original source lines" do
    original = crash_line()
    instrument!([SampleDep.Crasher])
    assert crash_line() == original
  end

  test "gives each comparison in a body its own site" do
    assert {:ok, %{cmp_sites: 8}} = Instrument.instrument([SampleDep.Operators])
    instrument!([SampleDep.Operators])

    assert SampleDep.Operators.equal(1, 1.0)
    refute SampleDep.Operators.strict(1, 1.0)
    assert SampleDep.Operators.different(:a, :b)
    assert SampleDep.Operators.ordered(1, 2) == {true, false}
    assert SampleDep.Operators.literal("literal")
    assert SampleDep.Operators.filter([0, 1, 2, 3]) == [2, 3]
    refute SampleDep.Operators.constants()

    refute SampleDep.Operators.in_order(self(), :left, :right)
    assert {:messages, [:left, :right]} = Process.info(self(), :messages)
  end

  test "logs what patterns compare with in every clause" do
    assert {:ok, %{cmp_sites: 15}} = Instrument.instrument([SampleDep.Patterns])
    instrument!([SampleDep.Patterns])

    assert SampleDep.Patterns.prefix("GET /") == :get
    assert SampleDep.Patterns.prefix("POST /") == :post
    assert SampleDep.Patterns.prefix("PUT /") == "PUT /"
    assert SampleDep.Patterns.offset("1234TAG") == :tagged
    assert SampleDep.Patterns.offset("1234NOT") == :untagged
    assert SampleDep.Patterns.after_byte("xOK") == ?x
    assert SampleDep.Patterns.after_byte(:not_a_binary) == :no
    assert SampleDep.Patterns.unknown_offset(<<2, "abEND">>) == 2
    assert SampleDep.Patterns.single_byte("b") == :no
    assert SampleDep.Patterns.in_case("CASE!") == :case
    assert SampleDep.Patterns.in_case("other") == :other
    assert SampleDep.Patterns.nested({:ok, ["TAG!"]}) == :tagged
    assert SampleDep.Patterns.nested(%{"type" => "exact"}) == :exact
    assert SampleDep.Patterns.nested({:ok, ["NOT"]}) == {:ok, ["NOT"]}
    assert SampleDep.Patterns.integer(0xCAFEBABE) == :magic
    assert SampleDep.Patterns.integer(1) == 1
    assert SampleDep.Patterns.float(1.5) == :float
    assert SampleDep.Patterns.float(2) == 2
    assert SampleDep.Patterns.in_fn(["FN!", "no"]) == [:fn, "no"]
    assert SampleDep.Patterns.in_match("MATCH!") == "!"
    assert_raise MatchError, fn -> SampleDep.Patterns.in_match("NOPE") end
    assert SampleDep.Patterns.twice({"same", "same"}) == "same"
    assert SampleDep.Patterns.twice({"one", "two"}) == {"one", "two"}
    assert SampleDep.Patterns.both("same", "same") == :same
    assert SampleDep.Patterns.both("one", "two") == :different
    assert SampleDep.Patterns.match_twice({"same", "same"}) == "same"
    assert_raise MatchError, fn -> SampleDep.Patterns.match_twice({"one", "two"}) end
  end

  test "logs what calls to compare functions compare" do
    assert {:ok, %{cmp_sites: 14}} = Instrument.instrument([SampleDep.CompareFunctions])
    instrument!([SampleDep.CompareFunctions])

    assert SampleDep.CompareFunctions.prefix("PREFIX!")
    refute SampleDep.CompareFunctions.prefix("other")
    assert SampleDep.CompareFunctions.prefixes("POST /")
    assert SampleDep.CompareFunctions.suffix("data.json")
    assert SampleDep.CompareFunctions.contains("haystack needle")
    assert SampleDep.CompareFunctions.match("to find") == {3, 4}
    assert SampleDep.CompareFunctions.literal_first("stack")
    assert SampleDep.CompareFunctions.table("omega") == 2
    assert SampleDep.CompareFunctions.single_byte("a,b")
    assert SampleDep.CompareFunctions.runtime("abc", "ab")
    assert SampleDep.CompareFunctions.replace("a\r\nb") == "a\nb"
    assert SampleDep.CompareFunctions.trim("data.json") == "data"
    assert SampleDep.CompareFunctions.contains_op("a needle")
    assert SampleDep.CompareFunctions.member("GET", ["GET", "POST"])
    assert SampleDep.CompareFunctions.not_compare("doc") == "doc/index.html"
  end

  test "logs the literal keys map lookups and patterns expect" do
    assert {:ok, %{cmp_sites: 11}} = Instrument.instrument([SampleDep.Keys])
    instrument!([SampleDep.Keys])

    assert SampleDep.Keys.get(%{"type" => 1}) == 1
    assert SampleDep.Keys.access(%{"kind" => 2}) == 2
    assert SampleDep.Keys.path(%{"outer" => %{"inner" => 3}}) == 3
    assert SampleDep.Keys.has_key(%{"type" => 1})
    assert SampleDep.Keys.fetch(%{"type" => 1}) == {:ok, 1}
    assert SampleDep.Keys.head(%{"type" => 4}) == 4
    assert SampleDep.Keys.head(%{"tpye" => 5}) == %{"tpye" => 5}
    assert SampleDep.Keys.nested_value(%{"data" => %{"type" => 9}}) == 9
    assert SampleDep.Keys.nested_value(%{"data" => %{}}) == %{"data" => %{}}
    assert SampleDep.Keys.nested({:ok, %{"data" => 6}}) == 6
    assert SampleDep.Keys.nested({:ok, %{}}) == :error
    assert SampleDep.Keys.single_byte(%{"x" => 7}) == 7
    assert SampleDep.Keys.runtime(%{"k" => 8}, "k") == 8
  end

  test "logs what guards compare bound variables with" do
    assert {:ok, %{cmp_sites: 11}} = Instrument.instrument([SampleDep.Guards])
    instrument!([SampleDep.Guards])

    assert SampleDep.Guards.equal("exact") == :exact
    assert SampleDep.Guards.equal("other") == "other"
    assert SampleDep.Guards.integer(70_001) == :big
    assert SampleDep.Guards.integer(1) == 1
    assert SampleDep.Guards.float(2.5) == :float
    assert SampleDep.Guards.float(2) == 2
    assert SampleDep.Guards.segment("MAGIC!") == :magic
    assert SampleDep.Guards.segment(<<0xCAFEBABE::32-little>>) == :little
    assert SampleDep.Guards.segment("other") == "other"
    assert SampleDep.Guards.nested({:ok, %{"type" => "two"}}) == "two"
    assert SampleDep.Guards.nested({:ok, %{"type" => "three"}}) == {:ok, %{"type" => "three"}}
    assert SampleDep.Guards.map_key(%{"type" => 1}) == :type
    assert SampleDep.Guards.map_key(%{}) == :none
    assert SampleDep.Guards.same("same", "same") == :same
    assert SampleDep.Guards.same("one", "two") == "one"
    assert SampleDep.Guards.pair({1, 1}) == :pair
    assert SampleDep.Guards.pair({1, 2}) == {1, 2}
    assert SampleDep.Guards.computed("long") == :long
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
    module = erlang_module!(dir, erlang_fixture("instrument_export_all.erl"), [:export_all])
    instrument!([module])

    assert module.hidden() == :secret
  end

  @tag :tmp_dir
  test "leaves catch clauses' patterns alone", %{tmp_dir: dir} do
    module = erlang_module!(dir, erlang_fixture("instrument_catch.erl"))
    instrument!([module])

    assert module.catches("stop") == :stopped
    assert module.catches(:other) == :other
  end

  @tag :tmp_dir
  test "leaves comprehension filters that are guard tests alone", %{tmp_dir: dir} do
    module = erlang_module!(dir, erlang_fixture("instrument_filters.erl"))
    instrument!([module])

    # An error in a guard filter skips the element.
    assert module.records([{:r, 1, 2}, :foo]) == [{:r, 1, 2}]
    assert module.heads([[], [2], [0], [5]]) == [[2], [5]]
    assert module.bins([1, 2, :a]) == <<2>>
  end

  @tag :tmp_dir
  test "evaluates a compare function's arguments in order", %{tmp_dir: dir} do
    module = erlang_module!(dir, erlang_fixture("instrument_order.erl"))
    instrument!([module])

    assert module.lookup("ab") == :value
    assert {:messages, [:value, "ab"]} = Process.info(self(), :messages)
  end

  @tag :tmp_dir
  test "skips constant binaries that can't be built", %{tmp_dir: dir} do
    module = erlang_module!(dir, erlang_fixture("instrument_unbuildable.erl"))
    instrument!([module])

    assert module.surrogate("x") == :b
    assert_raise ArgumentError, fn -> module.compare("abc") end
    assert module.huge(<<1>>) == :b
  end

  # `maybe` is on by default from OTP 27.
  @tag :tmp_dir
  @tag otp: 27
  test "leaves `maybe` patterns alone", %{tmp_dir: dir} do
    module = erlang_module!(dir, erlang_fixture("instrument_maybe.erl"))
    instrument!([module])

    assert module.maybes({:ok, "GO!"}) == "GO!"
    assert module.maybes(:nope) == :no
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

  # The VM logs the failed on_load.
  @tag :capture_log
  @tag :tmp_dir
  test "load leaves a module that can't be reloaded running uninstrumented", %{tmp_dir: dir} do
    module = erlang_module!(dir, erlang_fixture("instrument_on_load.erl"))
    on_exit(fn -> :persistent_term.erase({module, :loaded}) end)
    {:module, ^module} = :code.ensure_loaded(module)
    original = module.module_info(:md5)

    {:ok, %{binaries: binaries}} = Instrument.instrument([module, SampleDep.Classifier])
    restore_on_exit([SampleDep.Classifier])

    assert Instrument.load(binaries) == :ok
    assert module.module_info(:md5) == original
  end

  # The VM also logs the refusal.
  @tag :capture_log
  test "load reports a module the VM refuses to load" do
    compiled = [{SampleDep.Classifier, ~c"classifier.beam", "not a BEAM file"}]
    assert Instrument.load(compiled) == {:error, {SampleDep.Classifier, :badfile}}
  end

  test "load reloads sticky modules" do
    {:module, :pg} = :code.ensure_loaded(:pg)
    assert :code.is_sticky(:pg)
    original = :pg.module_info(:md5)

    instrument!([:pg])
    refute :pg.module_info(:md5) == original
  end
end
