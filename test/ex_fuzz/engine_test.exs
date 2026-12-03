defmodule ExFuzz.EngineTest do
  use ExUnit.Case, async: false

  alias ExFuzz.Engine

  defp opts(overrides \\ %{}) do
    Map.merge(
      %{
        coverage_probes: 8,
        cmp_sites: 0,
        tokens: [],
        seeds: [["AAAA"]],
        max_input_len: 4096,
        rng_seed: 42
      },
      overrides
    )
  end

  test "coverage probes write into the coverage map and next resets it" do
    {:ok, engine} = Engine.new(opts())
    Engine.coverage_hit(5)
    Engine.coverage_hit(5)
    assert Engine.coverage_get(5) == 2
    Engine.next(engine)
    assert Engine.coverage_get(5) == 0
  end

  # Starts a trace run, the first round's first input, during which the comparison probes record.
  defp trace_run(cmp_sites \\ 1) do
    {:ok, engine} = Engine.new(opts(%{cmp_sites: cmp_sites}))
    run_the_seed(engine)
    Engine.next(engine)
    engine
  end

  test "comparison probes record only during a trace run, until it's reported" do
    {:ok, engine} = Engine.new(opts(%{cmp_sites: 1}))
    Engine.cmp_const(0, "MAGIC", "MAGIX")
    assert Engine.cmp_get(0) == []

    run_the_seed(engine)
    Engine.next(engine)
    Engine.cmp_const(0, "MAGIC", "MAGIX")
    assert Engine.cmp_get(0) == [{"MAGIC", "MAGIX"}]

    Engine.report(engine, :ok)
    assert Engine.cmp_get(0) == []
  end

  test "cmp_pair and cmp_const log integers" do
    trace_run(2)
    Engine.cmp_pair(0, 1, 70_000)
    Engine.cmp_const(1, 0xCAFEBABE, 7)
    assert Engine.cmp_get(0) == [{1, 70_000}]
    assert Engine.cmp_get(1) == [{0xCAFEBABE, 7}]
  end

  test "a binary compared with a map or a list is logged against its keys or elements" do
    trace_run(2)
    Engine.cmp_pair(0, %{"tpye" => 1, atom: 2}, "type")
    Engine.cmp_pair(1, "b", ["a", "b", 3])
    assert Engine.cmp_get(0) == [{"type", "tpye"}]
    assert Engine.cmp_get(1) == [{"b", "a"}, {"b", "b"}]
  end

  test "floats are logged as their 64 bits" do
    trace_run(3)
    Engine.cmp_pair(0, 1.5, 2.25)
    Engine.cmp_const(1, 1.5, 2)
    Engine.cmp_expected(2, 2, [{[], 1.5}])
    assert Engine.cmp_get(0) == [{bits(1.5), bits(2.25)}]
    assert Engine.cmp_get(1) == [{bits(1.5), bits(2.0)}]
    assert Engine.cmp_get(2) == [{bits(1.5), bits(2.0)}]
  end

  defp bits(float) do
    <<bits::64>> = <<float::float>>
    bits
  end

  test "terms that aren't binaries or numbers aren't logged" do
    trace_run()
    Engine.cmp_pair(0, :atom, %{})
    assert Engine.cmp_get(0) == []
  end

  test "cmp_expected logs a literal against the whole term or the bytes at an offset" do
    trace_run(4)
    Engine.cmp_expected(0, "exactly", [{[], "exact"}])
    Engine.cmp_expected(1, "headers:MAGIX!", [{[], 8, "MAGIC"}])
    Engine.cmp_expected(2, "data.jsno", [{[], -5, ".json"}])
    Engine.cmp_expected(3, "ab", [{[], 8, "MAGIC"}])
    assert Engine.cmp_get(0) == [{"exact", "exactly"}]
    assert Engine.cmp_get(1) == [{"MAGIC", "MAGIX"}]
    assert Engine.cmp_get(2) == [{".json", ".jsno"}]
    assert Engine.cmp_get(3) == [{"MAGIC", ""}], "as many bytes as there are"
  end

  test "cmp_expected follows paths through tuples, lists and maps, a site per entry" do
    trace_run(3)
    term = {:ok, %{"data" => [7], "tpye" => 1}}
    Engine.cmp_expected(0, term, [{[1, "data", 0], 0xCAFEBABE}, {[1], "type"}, {[2], "none"}])
    assert Engine.cmp_get(0) == [{0xCAFEBABE, 7}]
    assert Engine.cmp_get(1) == [{"type", "data"}, {"type", "tpye"}]
    assert Engine.cmp_get(2) == [], "nothing at that path"
  end

  test "cmp_paths logs the values at two paths against each other" do
    trace_run()
    Engine.cmp_paths(0, {"left", {"rihgt"}}, [0], [1, 0])
    assert Engine.cmp_get(0) == [{"left", "rihgt"}]
  end

  # Runs the engine's only seed and its 4 calibration runs, so the next input is past calibration.
  defp run_the_seed(engine) do
    for _run <- 0..4 do
      Engine.next(engine)
      Engine.report(engine, :ok)
    end
  end

  test "hands out the seeds first, adding those that reach new coverage to the corpus" do
    {:ok, engine} = Engine.new(opts(%{seeds: [["one"], ["two"], ["three"]]}))
    assert Engine.next(engine) == ["one"]
    assert Engine.report(engine, :ok) == :none
    assert Engine.next(engine) == ["two"]
    Engine.coverage_hit(0)
    assert Engine.report(engine, :ok) == :none
    assert Engine.next(engine) == ["three"]
    assert Engine.report(engine, :ok) == :none
    # "one" for the entry counter and "two" for probe 0.
    assert %{corpus: 2} = Engine.stats(engine)
  end

  test "hands out a seed's inputs in order" do
    {:ok, engine} = Engine.new(opts(%{seeds: [["one", "two"]]}))
    assert Engine.next(engine) == ["one", "two"]
  end

  test "reports new coverage as a :corpus verdict" do
    {:ok, engine} = Engine.new(opts())
    run_the_seed(engine)
    Engine.next(engine)
    Engine.coverage_hit(0)
    assert Engine.report(engine, :ok) == :corpus
    Engine.next(engine)
    Engine.coverage_hit(0)
    assert Engine.report(engine, :ok) == :none
  end

  test "reports crashes and timeouts as :solution verdicts" do
    {:ok, engine} = Engine.new(opts())
    run_the_seed(engine)
    Engine.next(engine)
    assert Engine.report(engine, :crash) == :solution
    Engine.next(engine)
    assert Engine.report(engine, :timeout) == :solution
    assert %{solutions: 2} = Engine.stats(engine)
  end

  test "rejects invalid options with an error tuple" do
    assert {:error, message} = Engine.new(opts(%{coverage_probes: 0}))
    assert message =~ "coverage_probes"

    assert {:error, _} = Engine.new(opts(%{max_input_len: 0}))
    assert {:error, _} = Engine.new(opts(%{seeds: []}))

    assert {:error, message} = Engine.new(opts(%{seeds: [["one"], ["two", "three"]]}))
    assert message =~ "seeds"
  end

  test "raises on out-of-protocol calls instead of corrupting the engine" do
    {:ok, engine} = Engine.new(opts())
    assert_raise ErlangError, ~r/no inputs are pending/, fn -> Engine.report(engine, :ok) end
    Engine.next(engine)
    assert_raise ErlangError, ~r/must be reported first/, fn -> Engine.next(engine) end
    assert_raise ArgumentError, fn -> Engine.report(engine, :bogus) end
    assert Engine.report(engine, :ok) in [:none, :corpus]
  end
end
