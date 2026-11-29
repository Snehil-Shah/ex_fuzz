defmodule ExFuzz.FuzzSampleDepTest do
  use ExUnit.Case, async: false

  import ExFuzz.TestHelpers

  alias ExFuzz.{Coordinator, Worker}

  @context %{module: FuzzSampleDepTest, test: :"fuzz something"}

  setup do
    clear_corpus(FuzzSampleDepTest)
    on_exit(fn -> clear_corpus(FuzzSampleDepTest) end)
  end

  # Fuzzes `target` for up to `budget` runs.
  defp find(target, module, budget \\ 200_000) do
    restore_on_exit(module)

    settings =
      Worker.encode_settings(
        origin: self(),
        io: self(),
        max_input_len: 64,
        rng_seed: 1,
        max_execs: budget
      )

    case Worker.run(settings, @context, ["AAAA"], [module], 1_000, target) do
      {:solution, solution, _path} -> solution
      :ok -> nil
    end
  end

  test "finds a bug behind a byte per clause" do
    assert %{input: "FUZZ" <> _} = find(&SampleDep.ClauseChain.check/1, SampleDep.ClauseChain)
  end

  test "finds a bug behind a literal in a binary pattern" do
    assert %{input: "MAGIC" <> _} = find(&SampleDep.Magic.check/1, SampleDep.Magic)
  end

  test "finds a bug past a nesting depth" do
    assert %{input: "[[[[[[[[[[[[[[[[[" <> _} =
             find(&SampleDep.Nesting.check/1, SampleDep.Nesting, 10_000)
  end

  # The crashing server logs its error report.
  @tag :capture_log
  test "finds a crash in another process" do
    assert %{input: "CALL" <> _, outcome: {:crash, :exit, _, _}} =
             find(&SampleDep.Server.check/1, SampleDep.Server)
  end

  test "finds a bug behind a checksum" do
    assert %{input: <<sum::32-little, data::binary>>} =
             find(&SampleDep.Checksum.check/1, SampleDep.Checksum)

    assert sum == :erlang.phash2(data, 2 ** 32)
  end

  test "finds an infinite loop" do
    assert %{input: "L" <> _, outcome: {:timeout, _}} =
             find(&SampleDep.Loop.check/1, SampleDep.Loop)
  end

  test "finds a bug that fills the atom table" do
    dump = Coordinator.crash_dump()
    File.rm(dump)
    # It lists every atom: ~100 MB.
    on_exit(fn -> File.rm(dump) end)
    on_exit(fn -> clear_corpus(ExFuzz.Fixtures.FuzzTest) end)

    {result, _output} =
      with_node_io(fn ->
        Coordinator.run(
          report_to: self(),
          test: {"test/fixtures/fuzz_fixture.exs", "fuzz fills the atom table"},
          max_input_len: 64,
          rng_seed: 1
        )
      end)

    assert {:node_down, {:exit_status, _}} = result
    assert File.read!(dump) =~ "no more index entries in atom_tab"
  end
end
