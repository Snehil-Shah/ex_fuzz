defmodule ExFuzz.Scope do
  @moduledoc false

  # This module answers: "What to instrument?"

  # The calls compiled from `.exs` files.
  @trace __MODULE__

  @doc """
  The instrumentation scope of the fuzz test `test` of `module`.

  Options:
    * `:include` - additional modules to include for instrumentation.
    * `:exclude` - modules to exclude from instrumentation.
  """
  @spec modules(module(), atom(), include: [module()], exclude: [module()]) :: [module()]
  def modules(module, test, opts) do
    project = Mix.Project.config()[:app]
    apps = MapSet.delete(MapSet.new([project | Mix.Project.deps_apps()]), :ex_fuzz)
    project_modules = Application.spec(project, :modules) || []
    included = Keyword.get(opts, :include, [])
    excluded = MapSet.new(Keyword.get(opts, :exclude, []) ++ Application.spec(:ex_fuzz, :modules))

    start =
      for module <- included ++ project_modules ++ called_by_test(module, test),
          module in included or app(module) in apps,
          not MapSet.member?(excluded, module),
          uniq: true,
          do: module

    # NOTE: Seen from the start, so `follow/3` never takes excluded modules or walks past them.
    start
    |> follow(MapSet.union(MapSet.new(start), excluded), apps)
    |> MapSet.difference(excluded)
    |> MapSet.to_list()
  end

  # The modules the fuzz test `test` of `module` calls.
  defp called_by_test(module, test) do
    # ExUnit defines each test as a function of the context.
    caller = {module, {test, 1}}
    follow_traced([caller], MapSet.new([caller]), MapSet.new())
  end

  @doc """
  Traces the calls compiled from `.exs` files.

  Install it in the worker node before `mix test` compiles the test files.
  """
  @spec install_tracer() :: :ok
  def install_tracer do
    :ets.new(@trace, [:named_table, :public, :bag, write_concurrency: true])
    Code.put_compiler_option(:tracers, [__MODULE__ | Code.get_compiler_option(:tracers)])
    :ok
  end

  @doc false
  # Only calls from functions are kept, as a module's body runs during compilation.
  def trace({kind, _meta, module, _name, _arity}, %{function: {_, _}} = env)
      when kind in [:remote_function, :imported_function],
      do: record(env, module)

  def trace({:local_function, _meta, name, arity}, %{function: {_, _}} = env),
    do: record(env, {name, arity})

  def trace(_event, _env), do: :ok

  defp record(env, callee) do
    if Path.extname(env.file) == ".exs",
      do: :ets.insert(@trace, {{env.module, env.function}, callee})

    :ok
  end

  defp follow_traced([], _seen, called), do: called |> MapSet.to_list() |> Enum.sort()

  defp follow_traced([{module, function} | rest], seen, called) do
    {next, called} =
      Enum.reduce(traced_calls(module, function), {[], called}, fn
        {_name, _arity} = local, {next, called} ->
          {[{module, local} | next], called}

        callee, {next, called} ->
          case traced_functions(callee) do
            [] -> {next, MapSet.put(called, callee)}
            functions -> {Enum.map(functions, &{callee, &1}) ++ next, called}
          end
      end)

    next = next |> Enum.uniq() |> Enum.reject(&MapSet.member?(seen, &1))
    follow_traced(rest ++ next, MapSet.union(seen, MapSet.new(next)), called)
  end

  # What `function` of `module` calls.
  defp traced_calls(module, function), do: lookup({module, function}, :"$1")

  # The traced functions of `module`.
  defp traced_functions(module), do: lookup({module, :"$1"}, :_)

  defp lookup(caller, callee) do
    if :ets.whereis(@trace) == :undefined,
      do: [],
      else: @trace |> :ets.match({caller, callee}) |> List.flatten() |> Enum.uniq()
  end

  # `modules`, and every module they call, recursively, that belongs to one of `apps`.
  defp follow([], seen, _apps), do: seen

  defp follow(modules, seen, apps) do
    next =
      for module <- modules,
          called <- calls(module),
          not MapSet.member?(seen, called),
          app(called) in apps,
          uniq: true,
          do: called

    follow(next, MapSet.union(seen, MapSet.new(next)), apps)
  end

  # Direct calls and captures (`&Mod.fun/1`).
  defp calls(module) do
    case :code.get_object_code(module) do
      {^module, beam, _file} -> Enum.uniq(imports(module, beam) ++ captures(module, beam))
      :error -> []
    end
  end

  defp imports(module, beam) do
    case :beam_lib.chunks(beam, [:imports]) do
      {:ok, {^module, [imports: imports]}} -> Enum.map(imports, &elem(&1, 0))
      _ -> []
    end
  end

  defp captures(module, beam) do
    with {:ok, {^module, [debug_info: {:debug_info_v1, backend, data}]}} when data != :none <-
           :beam_lib.chunks(beam, [:debug_info]),
         {:ok, forms} <- backend.debug_info(:erlang_v1, module, data, []) do
      for {:function, _, _, _, clauses} <- forms, do: remote_funs(clauses, [])
    else
      _ -> []
    end
    |> List.flatten()
  end

  # `fun Mod:fun/Arity` with a literal module.
  defp remote_funs({:fun, _, {:function, {:atom, _, module}, _name, _arity}}, acc),
    do: [module | acc]

  defp remote_funs(tuple, acc) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> remote_funs(acc)

  defp remote_funs(list, acc) when is_list(list), do: Enum.reduce(list, acc, &remote_funs/2)
  defp remote_funs(_other, acc), do: acc

  defp app(module) do
    case :application.get_application(module) do
      {:ok, app} -> app
      :undefined -> nil
    end
  end
end
