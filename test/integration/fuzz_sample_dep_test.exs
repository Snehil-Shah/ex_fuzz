defmodule ExFuzz.FuzzSampleDepTest do
  use ExUnit.Case, async: false

  import ExFuzz.TestHelpers

  alias ExFuzz.{Coordinator, Generators, Worker}

  setup do
    clear_corpus(__MODULE__)
    on_exit(fn -> clear_corpus(__MODULE__) end)
  end

  # Fuzzes `target` on values of `:generator`, from `:seeds`, for up to `:budget` runs.
  defp find(context, target, module, opts \\ []) do
    restore_on_exit(module)
    generator = Keyword.get(opts, :generator, Generators.binary())
    decode = &Generators.__decode__(generator, &1)

    settings =
      Worker.encode_settings(
        origin: self(),
        io: self(),
        max_input_len: 64,
        rng_seed: 1,
        max_execs: Keyword.get(opts, :budget, 200_000)
      )

    seeds =
      for seed <- Keyword.get(opts, :seeds, ["AAAA"]) do
        {:ok, parts} = Generators.__encode__(generator, seed)
        parts
      end

    target = &target.(decode.(&1))

    case Worker.run(settings, context, seeds, 1_000, target, &[decode.(&1)]) do
      {:solution, %{inputs: inputs, outcome: outcome}, _path} ->
        %{input: decode.(inputs), outcome: outcome}

      :ok ->
        nil
    end
  end

  test "finds a bug behind a byte per clause", context do
    assert %{input: "FUZZ" <> _} =
             find(context, &SampleDep.ClauseChain.check/1, SampleDep.ClauseChain,
               budget: 1_000_000
             )
  end

  test "finds a bug behind a literal in a binary pattern", context do
    assert %{input: "MAGIC" <> _} = find(context, &SampleDep.Magic.check/1, SampleDep.Magic)
  end

  test "finds a bug past a nesting depth", context do
    assert %{input: "[[[[[[[[[[[[[[[[[" <> _} =
             find(context, &SampleDep.Nesting.check/1, SampleDep.Nesting, budget: 50_000)
  end

  # The crashing server logs its error report.
  @tag :capture_log
  test "finds a crash in another process", context do
    assert %{input: "CALL" <> _, outcome: {:crash, :exit, _, _}} =
             find(context, &SampleDep.Server.check/1, SampleDep.Server)
  end

  test "finds a bug behind a checksum", context do
    assert %{input: <<sum::32-little, data::binary>>} =
             find(context, &SampleDep.Checksum.check/1, SampleDep.Checksum)

    assert sum == :erlang.phash2(data, 2 ** 32)
  end

  test "finds a bug behind a map key", context do
    assert %{input: input} =
             find(context, &SampleDep.MapKey.check/1, SampleDep.MapKey, budget: 100)

    assert input =~ "type"
  end

  test "finds a bug behind a digest comparison", context do
    assert %{input: <<digest::binary-size(16), data::binary>>} =
             find(context, &SampleDep.Digest.check/1, SampleDep.Digest, budget: 50_000)

    assert digest == :crypto.hash(:md5, data)
  end

  test "finds a bug behind a guard comparing two variables", context do
    assert %{input: input} =
             find(context, &SampleDep.EqualGuard.check/1, SampleDep.EqualGuard,
               budget: 1_000,
               seeds: ["abcdefgh,ijklmnop"]
             )

    assert [same, same] = String.split(input, ",", parts: 2)
  end

  test "finds a bug behind a repeated variable", context do
    assert %{input: input} =
             find(context, &SampleDep.Repeated.check/1, SampleDep.Repeated,
               budget: 1_000,
               seeds: ["abcdefgh,ijklmnop"]
             )

    assert [same, same] = String.split(input, ",", parts: 2)
  end

  test "finds a bug behind an integer in a case", context do
    assert %{input: <<0xCAFEBABE::32-little, _::binary>>} =
             find(context, &SampleDep.IntegerCase.check/1, SampleDep.IntegerCase, budget: 1_000)
  end

  test "finds a bug behind a list element", context do
    assert %{input: [_, _, 0xC0FFEE | _]} =
             find(context, &SampleDep.ListElement.check/1, SampleDep.ListElement,
               generator: Generators.list_of(Generators.integer(), max_length: 4),
               budget: 10_000,
               seeds: [[]]
             )
  end

  test "finds an infinite loop", context do
    assert %{input: "L" <> _, outcome: {:timeout, _}} =
             find(context, &SampleDep.Loop.check/1, SampleDep.Loop)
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
