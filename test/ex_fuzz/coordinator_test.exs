defmodule ExFuzz.CoordinatorTest do
  use ExUnit.Case, async: false

  # Each test fuzzes a fuzz test of the fixture file in a worker node.

  import ExFuzz.TestHelpers

  alias ExFuzz.{Coordinator, Corpus, Fixtures}

  @fixture "test/fixtures/fuzz_fixture.exs"

  setup do
    clear_corpus(ExFuzz.Fixtures.FuzzTest)
    on_exit(fn -> clear_corpus(ExFuzz.Fixtures.FuzzTest) end)
  end

  @opts [max_input_len: 64, rng_seed: 1]

  # The first line of the fixture that contains `code`.
  defp line(code) do
    @fixture
    |> File.read!()
    |> String.split("\n")
    |> Enum.find_index(&String.contains?(&1, code))
    |> Kernel.+(1)
  end

  # The coordinator blocks, so it runs in a task and relays events to the test.
  defp coordinate(test, opts \\ []) do
    me = self()
    Task.async(fn -> Coordinator.run([report_to: me, test: test] ++ opts ++ @opts) end)
  end

  defp coordinate_at(code, opts \\ []), do: coordinate({@fixture, line(code)}, opts)

  defp await(task), do: Task.await(task, 30_000)

  test "fuzzes the fuzz target, which fails in ExUnit with the inputs" do
    original = SampleDep.Magic.module_info(:md5)

    {input, output} =
      with_node_io(fn ->
        task = coordinate_at(~s(fuzz "finds the planted bug"), max_time: 10_000)

        assert_receive {:ex_fuzz, :solution,
                        %{
                          inputs: ["MAGIC" <> _ = input],
                          outcome: {:crash, :error, %RuntimeError{}, _}
                        }},
                       30_000

        assert {:done, %{engine: %{solutions: 1}}, 2} = await(task)
        input
      end)

    assert output =~ "1) fuzz finds the planted bug (ExFuzz.Fixtures.FuzzTest)"
    assert output =~ ~r/\*\* \(ExFuzz.Error\) got RuntimeError \(magic\)\n\s+input: /
    assert output =~ "input: #{inspect(input)}\n"

    # Saved to the test's corpus.
    assert [{path, [^input]}] = Corpus.load(Fixtures.FuzzTest, :"fuzz finds the planted bug")
    assert output =~ "file:  #{path}\n"

    assert output =~
             "rerun: mix test #{@fixture}:#{line(~s(fuzz "finds the planted bug"))}\n"

    assert SampleDep.Magic.module_info(:md5) == original,
           "instrumented only in the worker node"
  end

  test "instruments what the fuzz test calls through a helper" do
    with_node_io(fn ->
      task = coordinate_at(~s(fuzz "finds the planted bug through a helper"), max_time: 10_000)
      assert_receive {:ex_fuzz, :solution, %{inputs: ["MAGIC" <> _]}}, 30_000
      assert {:done, %{engine: %{solutions: 1}}, 2} = await(task)
    end)
  end

  test "instruments what the fuzz test calls through a module of the test file" do
    with_node_io(fn ->
      task =
        coordinate_at(~s(fuzz "finds the planted bug through a module of the test file"),
          max_time: 10_000
        )

      assert_receive {:ex_fuzz, :solution, %{inputs: ["MAGIC" <> _]}}, 30_000
      assert {:done, %{engine: %{solutions: 1}}, 2} = await(task)
    end)
  end

  test "fuzzing starts from the test's saved inputs" do
    Corpus.save(Fixtures.FuzzTest, :"fuzz finds the planted bug", ["MAGIC"])

    with_node_io(fn ->
      # The fixture's seed, then the saved input.
      task = coordinate_at(~s(fuzz "finds the planted bug"), max_execs: 2)
      assert_receive {:ex_fuzz, :solution, %{inputs: ["MAGIC"]}}, 30_000
      assert {:done, %{engine: %{executions: 2, solutions: 1}}, 2} = await(task)
    end)
  end

  test "fuzzes typed inputs, and saves the failing values" do
    {_done, output} =
      with_node_io(fn ->
        task = coordinate_at(~s(fuzz "finds a bug behind typed inputs"), max_execs: 100_000)
        assert {:done, %{engine: %{solutions: 1}}, 2} = await(task)
      end)

    values = ["open sesame", 31_337, 2.5]

    assert [{path, ^values}] =
             Corpus.load(Fixtures.FuzzTest, :"fuzz finds a bug behind typed inputs")

    assert output =~ ~s(input: {"open sesame", 31337, 2.5}\n)
    assert output =~ "file:  #{path}\n"
  end

  test "fuzzes composite inputs, and saves their values" do
    {_done, output} =
      with_node_io(fn ->
        task = coordinate_at(~s(fuzz "finds a bug behind composite inputs"), max_execs: 100_000)
        assert {:done, %{engine: %{solutions: 1}}, 2} = await(task)
      end)

    inputs = [{"open sesame", 31_337}, 2.5]
    test = :"fuzz finds a bug behind composite inputs"
    assert [{path, ^inputs}] = Corpus.load(Fixtures.FuzzTest, test)
    assert output =~ ~s(input: {{"open sesame", 31337}, 2.5}\n)
    assert output =~ "file:  #{path}\n"
  end

  test "saves inputs that reach new coverage to the cache" do
    # Far too short to find the bug, long enough to reach new coverage.
    with_node_io(fn ->
      task = coordinate_at(~s(fuzz "reaches new coverage"), max_execs: 2_000)
      assert {:done, %{engine: %{solutions: 0}}, 0} = await(task)
    end)

    cached = Corpus.load_cache(Fixtures.FuzzTest, :"fuzz reaches new coverage")
    assert cached != []

    # The cached inputs and the fixture's own seed, run as seeds.
    seeds = length(cached) + 1

    with_node_io(fn ->
      task = coordinate_at(~s(fuzz "reaches new coverage"), max_execs: seeds)
      assert {:done, %{engine: %{corpus: corpus}}, _} = await(task)
      assert corpus in 2..seeds, "cached inputs reach coverage the fixture's seed doesn't"
    end)
  end

  test "skips cached inputs that no longer fit the fuzz test" do
    test = :"fuzz never crashes"
    path = Corpus.save_cache(Fixtures.FuzzTest, test, [123])
    Corpus.save_cache(Fixtures.FuzzTest, test, ["one", "too many"])
    File.write!(Path.join(Path.dirname(path), "broken"), "not a corpus file")

    with_node_io(fn ->
      task = coordinate_at(~s(fuzz "never crashes"), max_execs: 10)
      assert {:done, %{engine: %{executions: 10}}, 0} = await(task)
    end)
  end

  test "relays stats while fuzzing" do
    with_node_io(fn ->
      task =
        coordinate_at(~s(fuzz "never crashes"), max_time: 300, refresh_interval: 50)

      assert_receive {:ex_fuzz, :started,
                      %{module: Fixtures.FuzzTest, test: :"fuzz never crashes"}},
                     30_000

      assert_receive {:ex_fuzz, :stats, %{engine: %{executions: _}}}, 30_000
      assert {:done, %{engine: %{solutions: 0}}, 0} = await(task)
    end)
  end

  test "relays the worker node's stderr" do
    {_result, output} =
      with_node_io(fn ->
        task = coordinate_at(~s(fuzz "writes to stderr"), max_execs: 10)
        assert {:done, %{engine: %{executions: 10}}, 0} = await(task)
      end)

    assert output =~ "é"
  end

  test ":stop sent to the coordinator stops fuzzing" do
    with_node_io(fn ->
      task = coordinate_at(~s(fuzz "never crashes"))

      assert_receive {:ex_fuzz, :stats, _}, 30_000
      send(task.pid, :stop)
      assert {:done, %{engine: %{solutions: 0}}, 0} = await(task)
    end)
  end

  test ":stop before fuzzing starts stops the worker node" do
    with_node_io(fn ->
      task = coordinate_at(~s(fuzz "never crashes"))
      send(task.pid, :stop)
      assert await(task) == {:error, :stopped}
    end)
  end

  test "reports a fuzz test that calls nothing it can instrument" do
    with_node_io(fn ->
      task = coordinate_at(~s(fuzz "has nothing to instrument"))
      assert await(task) == {:error, :nothing_to_instrument}
    end)
  end

  test "selects the fuzz test by any line of it, as `mix test path:line` does" do
    with_node_io(fn ->
      line = line("SampleDep.Classifier.classify(data)")
      task = coordinate({@fixture, line}, max_execs: 100)
      assert {:done, %{engine: %{executions: 100}}, _} = await(task)
    end)
  end

  test "selects the fuzz test by its full name, as ExUnit prints it" do
    with_node_io(fn ->
      task = coordinate({@fixture, "fuzz in a describe never crashes either"}, max_execs: 100)

      assert {:done, %{engine: %{executions: 100}}, _} = await(task)
    end)
  end

  test "reports a run where no fuzz test fuzzed, with mix test's exit status" do
    {_result, output} =
      with_node_io(fn ->
        task = coordinate({@fixture, "no such test"})
        assert await(task) == {:not_started, {:exit_status, 1}}

        task = coordinate_at(~s(test "not a fuzz test"))
        assert await(task) == {:not_started, {:exit_status, 0}}
      end)

    assert output =~ "no test was executed"
  end

  test "passes :mix_args to the worker node's mix test" do
    with_node_io(fn ->
      task = coordinate_at(~s(fuzz "is slow"), mix_args: ["--timeout", "50"])

      assert_receive {:ex_fuzz, :solution, %{outcome: {:timeout, _}}}, 30_000
      assert {:done, %{engine: %{solutions: 1}}, 2} = await(task)
    end)
  end

  test "a worker node that dies hard writes its crash dump" do
    dump = Coordinator.crash_dump()
    File.rm(dump)

    with_node_io(fn ->
      task = coordinate_at(~s(fuzz "kills the VM with a crash dump"))
      assert {:node_down, {:exit_status, _}} = await(task)
    end)

    assert File.read!(dump) =~ "Slogan: fixture crash"
    refute File.exists?("erl_crash.dump")
  end

  test "reports a worker node whose VM dies" do
    with_node_io(fn ->
      task = coordinate_at(~s(fuzz "kills the VM"))
      assert {:node_down, {:exit_status, 7}} = await(task)
    end)
  end

  test "reports a worker node killed by a signal, as the OOM killer does: 128 + 9" do
    with_node_io(fn ->
      task = coordinate_at(~s(fuzz "is killed by a signal"))
      assert {:node_down, {:exit_status, 137}} = await(task)
    end)
  end
end
