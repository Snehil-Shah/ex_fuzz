defmodule ExFuzz do
  @moduledoc """
  Coverage-guided fuzz testing for Elixir.

      defmodule JasonTest do
        use ExUnit.Case
        use ExFuzz

        @tag timeout: 100
        fuzz "Jason never crashes", data <- binary(), seeds: ["{}", "[1]"] do
          with {:ok, term} <- Jason.decode(data) do
            assert Jason.decode!(Jason.encode!(term)) == term
          end
        end
      end

  Fuzz tests, defined with `fuzz/5`, run alongside your regular ExUnit tests,
  using the seed corpus as an ever-growing regression suite.
  Run only them with `mix test --only fuzz`.

  To start fuzzing a target, point `mix fuzz` at the test by its line or name:

      $ mix fuzz test/jason_test.exs:6
      $ mix fuzz test/jason_test.exs:"fuzz Jason never crashes"

  Failing inputs are saved as [seed corpus](corpus.md#saved-inputs) to `test/fixtures/fuzz/` and replayed by `mix test` from then on.
  To save them elsewhere, see [Configuration](configuration.md).
  """

  alias ExFuzz.{Corpus, Executor, Generators, Worker}

  # Worker environment settings. Defined by `ExFuzz.Coordinator` when dispatching fuzz workers.
  @worker_env "EX_FUZZ_WORKER"

  # Inputs a fuzz test takes at most.
  @max_inputs 8
  @fuzz_arities for arity <- 3..(@max_inputs + 4), do: {:fuzz, arity}

  defmodule Error do
    @moduledoc "Raised when an execution crashes or times out in a fuzz test."
    defexception [:message]
  end

  @doc false
  defmacro __using__(_opts) do
    quote do
      import ExFuzz, only: unquote(@fuzz_arities)
      import ExFuzz.Generators
    end
  end

  @doc """
  Defines a fuzz test with `message`, running its body as the target on generated inputs.

  Each input is drawn from a typed generator, like `data <- binary()`.
  See `ExFuzz.Generators` for all available generators.

  The test may also define a pattern, which will be matched against the test context.

  ## Options

    * `:seeds` - example inputs that fuzzing starts from, part of the [seed corpus](corpus.md#seeds).
      Each seed is a value, or a tuple of values when the test takes several inputs.
      Without seeds, fuzzing starts from each generator's default value.

  ## Tags

  Fuzz tests take ExUnit's tags, as described in `ExUnit.Case`:

    * `:capture_log` - captures the test's logs, printed only if it fails.
    * `:skip` - skips the test with the given reason.
    * `:timeout` - sets the timeout per execution, in milliseconds (defaults to `60_000`).
    * `:tmp_dir` - creates a temporary directory for the test and puts its path in the test context.

  Fuzz tests are tagged with `:fuzz` and take custom tags like any ExUnit test for filtering.

  ## Examples

      fuzz "Jason never crashes", data <- binary(), seeds: ["{}", "[1]"] do
        with {:ok, term} <- Jason.decode(data) do
          assert Jason.decode!(Jason.encode!(term)) == term
        end
      end

      fuzz "Earmark never crashes", md <- string(), gfm <- boolean(), seeds: [{"# Hi", true}] do
        EarmarkParser.as_ast(md, gfm: gfm)
      end

      fuzz "Statistex never crashes",
           samples <- list_of(float(), min_length: 1, max_length: 32),
           seeds: [[1.0, 2.5, 4.0]] do
        Statistex.statistics(samples)
      end

      fuzz "UUID never crashes",
           uuid <- string(:ascii, max_length: 45),
           seeds: ["550e8400-e29b-41d4-a716-446655440000"] do
        UUID.info(uuid)
      end

  You can start fuzzing the target using `mix fuzz`:

      $ mix fuzz test/jason_test.exs:"fuzz Jason never crashes"
  """
  defmacro fuzz(message, input, context \\ quote(do: _), opts \\ [], contents) do
    define(message, [input, context, opts], contents)
  end

  # More inputs, up to `@max_inputs`.
  for arity <- 6..(@max_inputs + 4) do
    args = Macro.generate_arguments(arity - 2, __MODULE__)

    @doc false
    defmacro fuzz(message, unquote_splicing(args), contents) do
      define(message, unquote(args), contents)
    end
  end

  defp define(message, args, do: block) do
    {inputs, rest} = Enum.split_while(args, &match?({:<-, _, [_, _]}, &1))
    inputs = inputs!(inputs, args)
    patterns = for {:<-, _, [pattern, _generator]} <- inputs, do: pattern
    generators = for {:<-, _, [_pattern, generator]} <- inputs, do: generator
    {context, opts} = context_and_opts!(rest)
    opts = Keyword.validate!(opts, seeds: [])
    full_context = Macro.var(:context, __MODULE__)
    ExUnit.plural_rule("fuzz", "fuzz")

    body =
      quote do
        # Not a tail call, so the test's own line stays in stack traces.
        ExFuzz.__run__(
          unquote(generators),
          unquote(Enum.map(inputs, &Macro.to_string/1)),
          unquote(opts[:seeds]),
          unquote(full_context),
          fn unquote(patterns) ->
            _ = unquote(block)
            :ok
          end
        )
      end

    # Binds the user's pattern and the whole context, which carries `:execution_timeout`.
    head = Macro.escape(quote(do: unquote(context) = unquote(full_context)))
    body = Macro.escape(body, unquote: true)

    quote bind_quoted: [message: message, head: head, body: body] do
      %{module: mod, file: file, line: line} = __ENV__
      # ExUnit's timeout applies to each execution.
      tags = [:fuzz, timeout: :infinity, execution_timeout: ExFuzz.__tag_timeout__(mod)]
      name = ExUnit.Case.register_test(mod, file, line, :fuzz, message, tags)
      def unquote(name)(unquote(head)), do: unquote(body)
    end
  end

  defp inputs!([], [input | _]), do: input!(input)

  defp inputs!(inputs, _args) when length(inputs) > @max_inputs do
    raise ArgumentError, "a fuzz test takes at most #{@max_inputs} inputs, got: #{length(inputs)}"
  end

  defp inputs!(inputs, _args), do: Enum.map(inputs, &input!/1)

  defp input!({:<-, _, [_pattern, _generator]} = input), do: input

  defp input!(input) do
    raise ArgumentError,
          "expected a fuzz input like `data <- binary()`, got: #{Macro.to_string(input)}"
  end

  # After inputs: an optional context pattern, then optional keyword options.
  defp context_and_opts!([]), do: {quote(do: _), []}

  defp context_and_opts!([arg]) do
    if Keyword.keyword?(arg), do: {quote(do: _), arg}, else: {arg, []}
  end

  defp context_and_opts!([context, []]), do: context_and_opts!([context])
  defp context_and_opts!([context, opts]) when is_list(opts), do: {context, opts}

  defp context_and_opts!(rest) do
    raise ArgumentError,
          "expected fuzz inputs, then an optional context pattern and options, got: " <>
            Enum.map_join(rest, ", ", &Macro.to_string/1)
  end

  # ExUnit tag timeout precedence: @tag, then @describetag, then @moduletag.
  @doc false
  def __tag_timeout__(mod) do
    [:tag, :describetag, :moduletag]
    |> Enum.flat_map(&(Module.get_attribute(mod, &1) || []))
    |> Enum.find_value(fn
      {:timeout, timeout} -> timeout
      tags when is_list(tags) -> Keyword.get(tags, :timeout)
      _tag -> nil
    end)
  end

  @doc false
  def __run__(generators, clauses, seeds, context, fun) do
    timeout = execution_timeout(context[:execution_timeout])
    generators!(generators, clauses)
    seeds = seeds!(seeds, generators, clauses)
    saved = saved!(Corpus.load(context.module, context.test), generators, clauses)

    # The body takes decoded inputs.
    decode = &decode(generators, &1)
    target = &fun.(decode.(&1))

    # If worker environment is defined, start the worker loop.
    case System.get_env(@worker_env) do
      nil ->
        replay(seeds, saved, timeout, target, decode)

      settings ->
        cached = cached(Corpus.load_cache(context.module, context.test), generators, clauses)
        seeds = Enum.uniq(seeds ++ Enum.map(saved ++ cached, &elem(&1, 1)))
        seeds = if seeds == [], do: [default_seed(generators)], else: seeds
        run_fuzzer(settings, context, seeds, timeout, target, decode)
    end
  end

  defp generators!(generators, clauses) do
    for {generator, clause} <- Enum.zip(generators, clauses),
        not is_struct(generator, Generators) do
      raise ArgumentError, "expected a generator in `#{clause}`, got: #{inspect(generator)}"
    end
  end

  defp decode(generators, inputs) do
    {inputs, []} =
      Enum.map_reduce(generators, inputs, fn generator, inputs ->
        {parts, rest} = Enum.split(inputs, Generators.__parts__(generator))
        {Generators.__decode__(generator, parts), rest}
      end)

    inputs
  end

  # Empty bytes, encoded.
  defp default_seed(generators), do: Enum.flat_map(generators, &Generators.__default__/1)

  defp seeds!(seeds, generators, clauses) do
    arity = length(generators)

    for seed <- seeds do
      inputs = if arity > 1 and is_tuple(seed), do: Tuple.to_list(seed), else: [seed]

      if not count?(inputs, arity) do
        raise ArgumentError,
              "seed #{inspect(seed)} doesn't match the fuzz test's number of inputs: " <>
                "expected #{arity}, got #{length(inputs)}"
      end

      case encode(generators, clauses, inputs) do
        {:ok, inputs} ->
          inputs

        {:error, clause, input} ->
          raise ArgumentError, "expected a seed value of `#{clause}`, got: #{inspect(input)}"
      end
    end
  end

  defp saved!(saved, generators, clauses) do
    for {path, inputs} <- saved do
      if not count?(inputs, length(generators)) do
        raise "corpus file #{path} doesn't match the fuzz test's number of inputs: " <>
                "expected #{length(generators)}, got #{length(inputs)}"
      end

      case encode(generators, clauses, inputs) do
        {:ok, inputs} ->
          {path, inputs}

        {:error, clause, input} ->
          raise "expected a value of `#{clause}` in corpus file #{path}, got: #{inspect(input)}"
      end
    end
  end

  # Filter out incompatible corpus from cache.
  defp cached(cached, generators, clauses) do
    for {path, inputs} <- cached,
        count?(inputs, length(generators)),
        {:ok, inputs} <- [encode(generators, clauses, inputs)],
        do: {path, inputs}
  end

  defp encode(generators, clauses, inputs) do
    results = Enum.zip_with(generators, inputs, &Generators.__encode__/2)

    case Enum.find_index(results, &(&1 == :error)) do
      nil -> {:ok, Enum.flat_map(results, fn {:ok, parts} -> parts end)}
      index -> {:error, Enum.at(clauses, index), Enum.at(inputs, index)}
    end
  end

  # Whether there are as many `inputs` as the fuzz test takes.
  defp count?(inputs, arity), do: length(inputs) == arity

  # Decoded inputs as written in `:seeds`.
  defp inspect_inputs([input]), do: inspect(input)
  defp inspect_inputs(inputs), do: inputs |> List.to_tuple() |> inspect()

  defp replay(seeds, saved, timeout, target, decode) do
    seed = &("seed:  " <> inspect_inputs(decode.(&1)))

    runs =
      Enum.map(seeds, &{&1, seed.(&1)}) ++
        for {path, inputs} <- saved, do: {inputs, seed.(inputs) <> "\nfile:  " <> path}

    for {inputs, label} <- runs do
      case Executor.run(target, inputs, timeout: timeout) do
        :ok -> :ok
        failure -> fail(failure, timeout, label)
      end
    end

    :ok
  end

  defp run_fuzzer(settings, context, seeds, timeout, target, decode) do
    case Worker.run(settings, context, seeds, timeout, target, decode) do
      :ok ->
        :ok

      {:solution, %{inputs: inputs, outcome: failure}, path} ->
        rerun = "mix test #{Path.relative_to_cwd(context.file)}:#{context.line}"
        inputs = inspect_inputs(decode.(inputs))
        fail(failure, timeout, "input: #{inputs}\nfile:  #{path}\nrerun: #{rerun}")

      {:error, reason} ->
        raise Error, "could not start fuzzing: #{inspect(reason)}"
    end
  end

  # ExUnit timeout precedence: --trace disables it, then the tag, then the config.
  defp execution_timeout(tag_timeout) do
    config = ExUnit.configuration()

    cond do
      config[:trace] -> :infinity
      tag_timeout -> tag_timeout
      true -> config[:timeout]
    end
  end

  @spec fail(Executor.outcome(), timeout(), String.t()) :: no_return()
  defp fail({:crash, :error, %ExUnit.AssertionError{} = error, stacktrace}, _timeout, label) do
    reraise %{error | message: error.message <> "\n" <> label}, stacktrace
  end

  defp fail({:crash, kind, reason, stacktrace}, _timeout, label) do
    {reason, stacktrace} = Exception.blame(kind, reason, stacktrace)
    raise_error(got(kind, reason), stacktrace, label)
  end

  defp fail({:timeout, stacktrace}, timeout, label) do
    raise_error("timed out after #{timeout} ms", stacktrace, label)
  end

  defp raise_error(message, stacktrace, label) do
    reraise Error, [message: message <> "\n" <> label], stacktrace
  end

  defp got(:error, exception),
    do: "got #{inspect(exception.__struct__)} (#{Exception.message(exception)})"

  defp got({:EXIT, pid}, reason), do: "got exit from #{inspect(pid)} (#{inspect(reason)})"
  defp got(kind, reason), do: "got #{kind} #{inspect(reason)}"
end
