defmodule ExFuzz.WorkerTest do
  use ExUnit.Case, async: false

  import ExFuzz.TestHelpers

  alias ExFuzz.{Corpus, Worker}

  defp settings(overrides) do
    Keyword.merge(
      [
        origin: self(),
        io: self(),
        max_input_len: 64,
        rng_seed: 1
      ],
      overrides
    )
  end

  setup do
    clear_corpus(__MODULE__)
    on_exit(fn -> clear_corpus(__MODULE__) end)
  end

  # Settings arrive encoded, as the coordinator hands them over.
  defp run(settings, context, target, decoder \\ & &1),
    do:
      Worker.run(
        Worker.encode_settings(settings),
        context,
        [["AAAA"]],
        1_000,
        fn [input] -> target.(input) end,
        decoder
      )

  test "fuzzes the target, then pushes the solution and :done, in order", context do
    restore_on_exit(SampleDep.ClauseChain)
    settings = settings(max_time: 5_000)

    assert {:solution,
            %{inputs: ["FUZZ" <> _] = inputs, outcome: {:crash, :error, %RuntimeError{}, _}},
            path} =
             run(settings, context, &SampleDep.ClauseChain.check/1)

    assert {path, inputs} in Corpus.load(__MODULE__, context.test), "saved to the corpus"

    origin = self()
    started = %{module: __MODULE__, test: context.test}
    assert_receive {:message, ^origin, {:ex_fuzz, :started, ^started}}
    assert_receive {:message, ^origin, {:ex_fuzz, :solution, %{inputs: ["FUZZ" <> _]}}}
    assert_receive {:message, ^origin, {:ex_fuzz, :done, %{engine: %{solutions: 1}}}}
  end

  test "caches inputs that reach new coverage", context do
    restore_on_exit(SampleDep.ClauseChain)
    decoder = fn [input] -> [byte_size(input)] end

    run(settings(max_execs: 2_000), context, &SampleDep.ClauseChain.check/1, decoder)

    cached = Corpus.load_cache(__MODULE__, context.test)
    assert cached != []
    assert Enum.all?(cached, &match?({_path, [size]} when is_integer(size), &1))
  end

  test "pushes stats while fuzzing, and :done when a budget is spent", context do
    restore_on_exit(SampleDep.Classifier)
    settings = settings(max_time: 200, refresh_interval: 20)

    assert run(settings, context, &SampleDep.Classifier.classify/1) == :ok
    assert_receive {:message, _, {:ex_fuzz, :stats, %{engine: %{executions: _}}}}
    assert_receive {:message, _, {:ex_fuzz, :done, %{engine: %{solutions: 0}}}}
  end

  test "stop/0 ends the run", context do
    restore_on_exit(SampleDep.Classifier)
    settings = settings(refresh_interval: 20)

    worker =
      Task.async(fn ->
        run(settings, context, &SampleDep.Classifier.classify/1)
      end)

    assert_receive {:message, _, {:ex_fuzz, :stats, _}}, 5_000
    assert Worker.stop() == :ok
    assert Task.await(worker) == :ok
    assert_receive {:message, _, {:ex_fuzz, :done, %{engine: %{solutions: 0}}}}
  end

  test "reports a fuzz test that calls nothing it can instrument", context do
    assert run(settings([]), context, &Enum.sort/1) == {:error, :nothing_to_instrument}
    assert_receive {:message, _, {:ex_fuzz, :error, :nothing_to_instrument}}
  end

  test "frees the registered name when it returns", context do
    run(settings([]), context, & &1)
    assert Process.whereis(Worker) == nil
  end
end
