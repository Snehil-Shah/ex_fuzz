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

  Fuzz tests run alongside your regular ExUnit tests,
  using the seed corpus as an ever-growing regression suite.
  Run only them with `mix test --only fuzz`.

  To start fuzzing a target, point `mix fuzz` at the test by line or name:

      $ mix fuzz test/jason_test.exs:6
      $ mix fuzz test/jason_test.exs:"fuzz Jason never crashes"

  Failing inputs are saved as seed corpus to `test/fixtures/fuzz/` and replayed by `mix test` from then on.
  You can configure this with `:corpus_dir` under the `:ex_fuzz` key of your project config.
  """

  alias ExFuzz.{Corpus, Executor, Scope, Worker}

  # Worker environment settings. Defined by `ExFuzz.Coordinator` when dispatching fuzz workers.
  @worker_env "EX_FUZZ_WORKER"

  # Inputs a fuzz test takes at most.
  @max_inputs 8
  @fuzz_arities for arity <- 3..(@max_inputs + 4), do: {:fuzz, arity}

  defmodule Error do
    @moduledoc "Raised when an input crashes or times out in a fuzz test."
    defexception [:message]
  end

  @doc false
  defmacro __using__(_opts) do
    quote do
      import ExFuzz, only: unquote(@fuzz_arities)
    end
  end

  @doc """
  Defines a fuzz test with `message`, running its body as the target, once per input.

  The test may also define a pattern, which will be matched against the test context.

  ## Options

    * `:seeds` - example inputs that fuzzing starts from, part of the seed corpus.

  ## Examples

      fuzz "Jason never crashes", data <- binary(), seeds: ["{}", "[1]"] do
        with {:ok, term} <- Jason.decode(data) do
          assert Jason.decode!(Jason.encode!(term)) == term
        end
      end

  You can start fuzzing the target using `mix fuzz`:

      $ mix fuzz test/jason_test.exs:"fuzz Jason never crashes"
  """
  defmacro fuzz(message, input, context \\ quote(do: _), opts \\ [], contents) do
    define(message, [input, context, opts], contents, __CALLER__)
  end

  # More inputs, up to `@max_inputs`.
  for arity <- 6..(@max_inputs + 4) do
    args = Macro.generate_arguments(arity - 2, __MODULE__)

    @doc false
    defmacro fuzz(message, unquote_splicing(args), contents) do
      define(message, unquote(args), contents, __CALLER__)
    end
  end

  defp define(message, args, [do: block], env) do
    {inputs, rest} = Enum.split_while(args, &match?({:<-, _, [_, _]}, &1))
    vars = inputs!(inputs, args)
    {context, opts} = context_and_opts!(rest)
    opts = Keyword.validate!(opts, seeds: [])
    # Instrumented along with the project.
    additional_modules = Scope.modules_called_by(block, env)
    full_context = Macro.var(:context, __MODULE__)
    ExUnit.plural_rule("fuzz", "fuzz")

    body =
      quote do
        # Not a tail call, so the test's own line stays in stack traces.
        ExFuzz.__run__(
          unquote(opts[:seeds]),
          unquote(length(vars)),
          unquote(additional_modules),
          unquote(full_context),
          fn unquote(vars) ->
            _ = unquote(block)
            :ok
          end
        )
      end

    # Binds the user's pattern and the whole context, which carries `:input_timeout`.
    head = Macro.escape(quote(do: unquote(context) = unquote(full_context)))
    body = Macro.escape(body, unquote: true)

    quote bind_quoted: [message: message, head: head, body: body] do
      %{module: mod, file: file, line: line} = __ENV__
      # ExUnit's timeout applies to each input.
      tags = [:fuzz, timeout: :infinity, input_timeout: ExFuzz.__tag_timeout__(mod)]
      name = ExUnit.Case.register_test(mod, file, line, :fuzz, message, tags)
      def unquote(name)(unquote(head)), do: unquote(body)
    end
  end

  defp inputs!([], [input | _]), do: input!(input)

  defp inputs!(inputs, _args) when length(inputs) > @max_inputs do
    raise ArgumentError, "a fuzz test takes at most #{@max_inputs} inputs, got: #{length(inputs)}"
  end

  defp inputs!(inputs, _args), do: Enum.map(inputs, &input!/1)

  defp input!({:<-, _, [var, {:binary, _, []}]}), do: var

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
  def __run__(seeds, arity, additional_modules, context, fun) do
    timeout = input_timeout(context[:input_timeout])
    seeds = seeds!(seeds, arity)
    saved = saved!(Corpus.load(context.module, context.test), arity)

    # If worker environment is defined, start the worker loop.
    case System.get_env(@worker_env) do
      nil ->
        replay(seeds, saved, timeout, fun)

      settings ->
        cached = saved!(Corpus.load_cache(context.module, context.test), arity)
        seeds = Enum.uniq(seeds ++ Enum.map(saved ++ cached, &elem(&1, 1)))
        # Without seeds, fuzzing starts from empty inputs.
        seeds = if seeds == [], do: [List.duplicate("", arity)], else: seeds
        run_fuzzer(settings, context, seeds, additional_modules, timeout, fun)
    end
  end

  defp seeds!(seeds, arity) do
    for seed <- seeds, inputs = seed!(seed) do
      if not count?(inputs, arity) do
        raise ArgumentError,
              "seed #{inspect(seed)} doesn't match the fuzz test's number of inputs: " <>
                "expected #{arity}, got #{length(inputs)}"
      end

      inputs
    end
  end

  defp saved!(saved, arity) do
    for {path, inputs} <- saved, not count?(inputs, arity) do
      raise "corpus file #{path} doesn't match the fuzz test's number of inputs: " <>
              "expected #{arity}, got #{length(inputs)}"
    end

    saved
  end

  # A seed as a list of inputs.
  defp seed!(seed) when is_binary(seed), do: [seed]

  defp seed!(seed) when is_tuple(seed) do
    inputs = Tuple.to_list(seed)
    if Enum.all?(inputs, &is_binary/1), do: inputs, else: invalid_seed!(seed)
  end

  defp seed!(seed), do: invalid_seed!(seed)

  defp invalid_seed!(seed) do
    raise ArgumentError,
          "expected each seed to be a binary or a tuple of binaries, got: #{inspect(seed)}"
  end

  # Whether there are as many `inputs` as the fuzz test takes.
  defp count?(inputs, arity), do: length(inputs) == arity

  # Inputs as written in `:seeds`.
  defp inspect_inputs([input]), do: inspect(input)
  defp inspect_inputs(inputs), do: inputs |> List.to_tuple() |> inspect()

  defp replay(seeds, saved, timeout, fun) do
    inputs =
      Enum.map(seeds, &{&1, "seed:  " <> inspect_inputs(&1)}) ++
        for {path, input} <- saved,
            do: {input, "seed:  #{inspect_inputs(input)}\nfile:  #{path}"}

    for {input, label} <- inputs do
      case Executor.run(fun, input, timeout: timeout) do
        :ok -> :ok
        failure -> fail(failure, timeout, label)
      end
    end

    :ok
  end

  defp run_fuzzer(settings, context, seeds, additional_modules, timeout, fun) do
    case Worker.run(settings, context, seeds, additional_modules, timeout, fun) do
      :ok ->
        :ok

      {:solution, %{input: input, outcome: failure}, path} ->
        rerun = "mix test #{Path.relative_to_cwd(context.file)}:#{context.line}"
        fail(failure, timeout, "input: #{inspect_inputs(input)}\nfile:  #{path}\nrerun: #{rerun}")

      {:error, reason} ->
        raise Error, "could not start fuzzing: #{inspect(reason)}"
    end
  end

  # ExUnit timeout precedence: --trace disables it, then the tag, then the config.
  defp input_timeout(tag_timeout) do
    config = ExUnit.configuration()

    cond do
      config[:trace] -> :infinity
      tag_timeout -> tag_timeout
      true -> config[:timeout]
    end
  end

  @spec fail(Executor.outcome(), timeout(), String.t()) :: no_return()
  defp fail({:crash, :error, %ExUnit.AssertionError{} = error, stacktrace}, _timeout, input) do
    reraise %{error | message: error.message <> "\n" <> input}, stacktrace
  end

  defp fail({:crash, kind, reason, stacktrace}, _timeout, input) do
    {reason, stacktrace} = Exception.blame(kind, reason, stacktrace)
    raise_error(got(kind, reason), stacktrace, input)
  end

  defp fail({:timeout, stacktrace}, timeout, input) do
    raise_error("timed out after #{timeout} ms", stacktrace, input)
  end

  defp raise_error(message, stacktrace, input) do
    reraise Error, [message: message <> "\n" <> input], stacktrace
  end

  defp got(:error, exception),
    do: "got #{inspect(exception.__struct__)} (#{Exception.message(exception)})"

  defp got({:EXIT, pid}, reason), do: "got exit from #{inspect(pid)} (#{inspect(reason)})"
  defp got(kind, reason), do: "got #{kind} #{inspect(reason)}"
end
