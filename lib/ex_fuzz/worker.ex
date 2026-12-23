defmodule ExFuzz.Worker do
  @moduledoc false

  # Fuzzes the target in the current worker node.
  # The coordinator starts that node as `mix test` for one fuzz test.
  # Events are pushed to the coordinator in the origin VM.

  alias ExFuzz.{Config, Corpus, Engine, Executor, Instrument, Runner, Scope}

  # libFuzzer's default.
  # TODO: Configurable
  @default_max_input_len 4_096

  @typedoc """
  A fuzzing option, passed on by the coordinator.

    * `:max_input_len` - in bytes. Defaults to #{@default_max_input_len}.
    * `:rng_seed` - see `t:ExFuzz.Engine.opts/0`.
    * `t:ExFuzz.Runner.budget/0`, `:min_heap_size`, `:refresh_interval` - see `ExFuzz.Runner.run/3`.
  """
  @type option ::
          {:max_input_len, pos_integer()}
          | {:rng_seed, non_neg_integer()}
          | {:min_heap_size, pos_integer()}
          | Runner.budget()
          | {:refresh_interval, pos_integer()}

  @typedoc """
  Encoded by the coordinator into the worker node's environment.

    * `t:option/0` - the fuzzing options.
    * `:origin` (required) - the coordinator, in the origin VM: who receives the events.
    * `:io` - the local process that relays events to `:origin`. Defaults to `:user`, the worker node's I/O server.
  """
  @type setting :: option() | {:origin, pid()} | {:io, Process.dest()}

  @typedoc "The running fuzz test's ExUnit context."
  @type context :: %{
          required(:module) => module(),
          required(:test) => atom(),
          optional(atom()) => term()
        }

  @type result :: :ok | {:solution, Runner.solution(), Path.t()} | {:error, term()}

  @doc "Encodes settings for the environment variable."
  @spec encode_settings([setting()]) :: String.t()
  def encode_settings(settings), do: settings |> :erlang.term_to_binary() |> Base.encode64()

  @doc "Decodes settings from `encode_settings/1`."
  @spec decode_settings(String.t()) :: [setting()]
  def decode_settings(encoded), do: encoded |> Base.decode64!() |> :erlang.binary_to_term([:safe])

  @doc """
  The end-to-end fuzzing session.

  Arguments:
    * `encoded` - the settings, from `encode_settings/1`.
    * `context` - the running ExUnit context.
    * `seeds` - the inputs fuzzing starts from.
    * `timeout` - milliseconds before an execution is killed.
    * `target` - fuzzed until it crashes, a budget is spent, or the worker receives `:stop`.
    * `decoder` - function to decode inputs before they're saved to the corpus.

  Pushes `{:ex_fuzz, :started, %{module: module, test: name}}`, the runner's stats, then the
  solution if there is one, then `{:ex_fuzz, :done, stats}`, or `{:ex_fuzz, :error, reason}`
  if fuzzing couldn't start.

  A solution is saved to the test's corpus, and returned with the path it was saved to. Inputs
  that reach new coverage are saved to the test's cache.
  """
  @spec run(
          String.t(),
          context(),
          [[binary()]],
          timeout(),
          Executor.target(),
          ([binary()] -> [Corpus.input()])
        ) :: result()
  def run(encoded, context, seeds, timeout, target, decoder) do
    settings = decode_settings(encoded)
    Process.register(self(), __MODULE__)
    forwarder = forwarder(settings)
    send(forwarder, {:ex_fuzz, :started, %{module: context.module, test: context.test}})

    cache = &Corpus.save_cache(context.module, context.test, decoder.(&1))

    case fuzz(settings, context, seeds, timeout, target, forwarder, cache) do
      {:done, stats} ->
        send(forwarder, {:ex_fuzz, :done, stats})
        :ok

      {:solution, solution, stats} ->
        path = Corpus.save(context.module, context.test, decoder.(solution.inputs))
        send(forwarder, {:ex_fuzz, :solution, solution})
        send(forwarder, {:ex_fuzz, :done, stats})
        {:solution, solution, path}

      {:error, reason} ->
        send(forwarder, {:ex_fuzz, :error, reason})
        {:error, reason}
    end
  after
    Process.unregister(__MODULE__)
  end

  @doc "Stops the running fuzz loop."
  @spec stop() :: :ok
  def stop do
    if worker = Process.whereis(__MODULE__), do: send(worker, :stop)
    :ok
  end

  @doc "Sends `:standard_error`'s output through `:user`, the worker node's I/O server."
  @spec forward_stderr() :: :ok
  def forward_stderr do
    user = Process.whereis(:user)
    relay = spawn(fn -> relay_io(user) end)
    Process.unregister(:standard_error)
    Process.register(relay, :standard_error)
    :ok
  end

  defp relay_io(user) do
    receive do
      {:io_request, _from, _reply_as, _request} = request -> send(user, request)
    end

    relay_io(user)
  end

  defp fuzz(settings, context, seeds, timeout, target, forwarder, cache) do
    with {:ok, modules} <- scope(context),
         {:ok, instrumented} <- Instrument.instrument(modules),
         {:ok, engine} <- Engine.new(engine_opts(settings, instrumented, seeds)),
         :ok <- Instrument.load(instrumented.binaries) do
      writer = cache_writer(cache)

      runner_opts =
        settings
        |> Keyword.take([:min_heap_size, :max_execs, :max_time, :refresh_interval])
        |> Keyword.merge(report_to: forwarder, corpus_to: writer, timeout: timeout)

      result = Runner.run(engine, target, runner_opts)
      await_writes(writer)
      result
    end
  end

  # Saves the runner's new corpus entries to the test's cache.
  defp cache_writer(cache), do: spawn_link(fn -> write_cache(cache) end)

  defp write_cache(cache) do
    receive do
      {:ex_fuzz, :corpus, inputs} ->
        Enum.each(inputs, cache)
        write_cache(cache)

      {:flush, from} ->
        send(from, :flushed)
    end
  end

  defp await_writes(writer) do
    send(writer, {:flush, self()})

    receive do
      :flushed -> :ok
    end
  end

  defp scope(context) do
    scope_opts = [include: Config.get(:include_modules), exclude: Config.get(:exclude_modules)]

    case Scope.modules(context.module, context.test, scope_opts) do
      [] -> {:error, :nothing_to_instrument}
      modules -> {:ok, modules}
    end
  end

  defp engine_opts(settings, instrumented, seeds) do
    %{
      coverage_probes: instrumented.coverage_probes,
      cmp_sites: instrumented.cmp_sites,
      tokens: instrumented.tokens,
      seeds: seeds,
      max_input_len: Keyword.get(settings, :max_input_len, @default_max_input_len),
      rng_seed: Keyword.get(settings, :rng_seed)
    }
  end

  defp forwarder(settings) do
    worker = self()
    io = Keyword.get(settings, :io, :user)
    origin = Keyword.fetch!(settings, :origin)

    spawn(fn ->
      ref = Process.monitor(worker)
      forward(io, origin, ref)
    end)
  end

  defp forward(io, origin, ref) do
    receive do
      # Comes after every event the worker sent.
      {:DOWN, ^ref, :process, _, _} ->
        :ok

      event ->
        # WARNING: Undocumented `:peer` behaviour: its I/O server (`:user`)
        # forwards `{:message, to, msg}` to `to` in the origin VM.
        send(io, {:message, origin, event})
        forward(io, origin, ref)
    end
  end
end
