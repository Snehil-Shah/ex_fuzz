defmodule ExFuzz.Executor do
  @moduledoc false

  # Runs a set of inputs in a fresh process, the way ExUnit runs each test.

  # Reduce GC pressure with a bigger starting heap.
  # The number was decided with some benchmarking on real targets.
  @default_min_heap_size 1_048_576

  @type outcome ::
          :ok
          | {:crash, kind :: term(), reason :: term(), Exception.stacktrace()}
          | {:timeout, Exception.stacktrace()}
  @type option :: {:timeout, timeout()} | {:min_heap_size, pos_integer()}
  @type target :: ([binary()] -> term())

  @doc """
  Runs `target.(inputs)` in a fresh process.

  Options:
    * `:timeout` (required) - milliseconds before the inputs are killed.
    * `:min_heap_size` - starting heap of the inputs' process, in words. Defaults to #{@default_min_heap_size}.
  """
  @spec run(target(), [binary()], [option()]) :: outcome()
  def run(target, inputs, opts) do
    timeout = Keyword.fetch!(opts, :timeout)
    min_heap_size = Keyword.get(opts, :min_heap_size, @default_min_heap_size)

    callers = [self() | Process.get(:"$callers", [])]

    {pid, ref} =
      Process.spawn(
        fn ->
          Process.put(:"$callers", callers)
          exit({:done, call(target, inputs)})
        end,
        [:monitor, min_heap_size: min_heap_size]
      )

    receive do
      {:DOWN, ^ref, :process, ^pid, reason} -> outcome(pid, reason)
    after
      timeout -> kill(pid, ref)
    end
  end

  defp call(target, inputs) do
    target.(inputs)
    :ok
  catch
    kind, reason -> {:crash, kind, reason, prune(__STACKTRACE__)}
  end

  defp outcome(_pid, {:done, outcome}), do: outcome
  # Killed by an exit signal before returning, e.g. from a linked process.
  defp outcome(pid, reason), do: {:crash, {:EXIT, pid}, reason, []}

  # Takes the stack trace before killing, so the report shows where the inputs hung.
  defp kill(pid, ref) do
    stacktrace = Process.info(pid, :current_stacktrace)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, :process, ^pid, reason} ->
        case stacktrace do
          {:current_stacktrace, stacktrace} -> {:timeout, prune(stacktrace)}
          # It finished right at the deadline.
          nil -> outcome(pid, reason)
        end
    end
  end

  # Ends a stack trace at the target.
  defp prune([{__MODULE__, _, _, _} | _]), do: []
  defp prune([frame | rest]), do: [frame | prune(rest)]
  defp prune([]), do: []
end
