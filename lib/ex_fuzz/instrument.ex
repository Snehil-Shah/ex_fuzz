defmodule ExFuzz.Instrument do
  @moduledoc false

  # Target abstract code instrumentation.

  @probe_module ExFuzz.Engine
  @coverage_hit_function :coverage_hit
  @cmp_pair_function :cmp_pair
  @cmp_const_function :cmp_const
  @cmp_expected_function :cmp_expected
  @cmp_paths_function :cmp_paths

  @comparisons [:==, :"=:=", :"/=", :"=/=", :<, :>, :"=<", :>=]

  @compare_functions [
    # Prefixes, suffixes and substrings.
    {String, :starts_with?},
    {String, :ends_with?},
    {String, :contains?},
    {String, :split},
    {String, :replace},
    {String, :replace_leading},
    {String, :replace_trailing},
    {String, :replace_prefix},
    {String, :replace_suffix},
    {String, :trim_leading},
    {String, :trim_trailing},
    {Kernel, :=~},
    {:binary, :match},
    {:binary, :matches},
    {:binary, :split},
    {:binary, :replace},
    {:string, :prefix},
    {:string, :find},
    # Key lookups.
    {Map, :get},
    {Map, :fetch},
    {Map, :fetch!},
    {Map, :has_key?},
    {:maps, :get},
    {:maps, :find},
    {:maps, :is_key},
    {Access, :get},
    {Kernel, :get_in},
    # Membership.
    {Enum, :member?},
    {Enum, :__in__},
    {:lists, :member},
    # Constant-time equality.
    {:crypto, :hash_equals}
  ]

  # Compare functions that look at the end of their subject.
  @suffix_functions [
    {String, :ends_with?},
    {String, :replace_trailing},
    {String, :replace_suffix},
    {String, :trim_trailing}
  ]

  @typedoc "An instrumented module, ready to load: name, original object-code path, binary."
  @type compiled :: {module(), charlist(), binary()}

  @doc "Instrument `modules` with probes, returning the loadable binaries, probe counts and tokens."
  @spec instrument([module()]) ::
          {:ok,
           %{
             binaries: [compiled()],
             coverage_probes: non_neg_integer(),
             cmp_sites: non_neg_integer(),
             tokens: [binary()]
           }}
          | {:error, term()}
  def instrument(modules) do
    with {:ok, probed, acc} <- instrument_modules(modules),
         {:ok, binaries} <- all_ok(parallel(probed, &compile/1)) do
      {:ok,
       %{
         binaries: binaries,
         coverage_probes: acc.coverage_probes,
         cmp_sites: acc.cmp_sites,
         tokens: acc.tokens
       }}
    end
  end

  @doc """
  Hot-load instrumented modules, replacing the running code.

  A module whose `-on_load` fails on reload, such as a NIF module, keeps running uninstrumented.
  """
  @spec load([compiled()]) :: :ok | {:error, {module(), term()}}
  def load(compiled) do
    Enum.reduce_while(compiled, :ok, fn {module, filename, binary}, :ok ->
      :code.purge(module)

      case :code.load_binary(module, filename, binary) do
        {:module, ^module} -> {:cont, :ok}
        {:error, reason} -> loaded_anyway(module, reason)
      end
    end)
  end

  # A NIF library refuses to load twice, so its module's reload fails while the running one stays.
  defp loaded_anyway(module, :on_load_failure) do
    if :erlang.module_loaded(module),
      do: {:cont, :ok},
      else: {:halt, {:error, {module, :on_load_failure}}}
  end

  defp loaded_anyway(module, reason), do: {:halt, {:error, {module, reason}}}

  defp parallel(items, fun) do
    items
    |> Task.async_stream(fun, timeout: :infinity, ordered: true)
    |> Enum.map(fn {:ok, result} -> result end)
  end

  defp all_ok(results) do
    case Enum.find(results, &match?({:error, _}, &1)) do
      nil -> {:ok, Enum.map(results, fn {:ok, value} -> value end)}
      error -> error
    end
  end

  defp instrument_modules(modules) do
    result =
      Enum.reduce_while(
        modules,
        {:ok, [], %{coverage_probes: 0, cmp_sites: 0, tokens: [], hoisted: []}},
        fn
          module, {:ok, probed, acc} ->
            with {:ok, beam, filename} <- object_code(module),
                 {:ok, forms} <- abstract_code(module, beam) do
              {forms, acc} = instrument_forms(forms, acc)
              {:cont, {:ok, [{module, filename, beam, forms} | probed], acc}}
            else
              error -> {:halt, error}
            end
        end
      )

    with {:ok, probed, acc} <- result do
      tokens = acc.tokens |> Enum.reverse() |> Enum.uniq()
      {:ok, Enum.reverse(probed), %{acc | tokens: tokens}}
    end
  end

  defp compile({module, filename, beam, forms}) do
    case :compile.forms(forms, [:binary, :return_errors | preserved_options(beam)]) do
      {:ok, ^module, binary} -> {:ok, {module, filename, binary}}
      {:error, errors, _warnings} -> {:error, {:compile_failed, module, errors}}
    end
  end

  defp object_code(module) do
    case :code.get_object_code(module) do
      {^module, beam, filename} -> {:ok, beam, filename}
      :error -> {:error, {:no_object_code, module}}
    end
  end

  defp abstract_code(module, beam) do
    with {:ok, {^module, [debug_info: {:debug_info_v1, backend, data}]}} when data != :none <-
           :beam_lib.chunks(beam, [:debug_info]),
         {:ok, forms} <- backend.debug_info(:erlang_v1, module, data, []) do
      {:ok, forms}
    else
      _ -> {:error, {:no_debug_info, module}}
    end
  end

  # Same filter as OTP's `cover`, which also recompiles from debug info.
  defp preserved_options(beam) do
    case :beam_lib.chunks(beam, [:compile_info]) do
      {:ok, {_, [compile_info: info]}} ->
        info |> Keyword.get(:options, []) |> Enum.filter(&preserve?/1)

      _ ->
        []
    end
  end

  defp preserve?(option) when option in [:export_all, :tuple_calls], do: true
  defp preserve?({:feature, _, setting}) when setting in [:enable, :disable], do: true
  defp preserve?(_), do: false

  # Insert a coverage probe into every clause of every function in `forms` and comparison probes
  # wherever they compare, numbering both from the next unused ids, and collect the tokens.
  # Returns the rewritten forms and the accumulator: `%{coverage_probes:, cmp_sites:, tokens:}`.
  defp instrument_forms(forms, acc) do
    {forms, acc} =
      Enum.map_reduce(forms, acc, fn
        # Generated by Elixir in every module and called often by the runtime: probing it is noise.
        {:function, _, :__info__, 1, _} = form, acc ->
          {form, acc}

        {:function, anno, name, arity, clauses}, acc ->
          {clauses, acc} = log_patterns(clauses, acc)
          {clauses, acc} = Enum.map_reduce(clauses, acc, &function_clause/2)
          {{:function, anno, name, arity, clauses}, acc}

        form, acc ->
          {form, acc}
      end)

    {functions, eof} = Enum.split_while(forms, &(not match?({:eof, _}, &1)))
    {functions ++ Enum.reverse(acc.hoisted) ++ eof, %{acc | hoisted: []}}
  end

  # Compile-time optimization: use a tail call for constant clauses to avoid reserving a stack frame.
  defp function_clause({:clause, anno, patterns, guards, [value]} = clause, acc) do
    if constant?(value),
      do:
        {{:clause, anno, patterns, guards, [hit_call(anno, acc.coverage_probes, [value])]},
         %{
           acc
           | coverage_probes: acc.coverage_probes + 1,
             tokens: tokens([patterns, guards], acc.tokens)
         }},
      else: walk(clause, acc)
  end

  defp function_clause(clause, acc), do: walk(clause, acc)

  defp walk({:clause, anno, patterns, guards, body}, acc) do
    id = acc.coverage_probes
    acc = %{acc | coverage_probes: id + 1, tokens: tokens([patterns, guards], acc.tokens)}
    {body, acc} = walk(body, acc)
    {{:clause, anno, patterns, guards, [hit_call(anno, id) | body]}, acc}
  end

  defp walk({:op, anno, op, left, right}, acc) when op in @comparisons do
    constants = Enum.filter([left, right], &constant?/1)
    acc = %{acc | tokens: tokens(constants, number_tokens(op, left, right, acc.tokens))}
    {[left, right], acc} = walk([left, right], acc)

    case constants do
      [_, _] -> {{:op, anno, op, left, right}, acc}
      _ -> {compare(anno, op, left, right, acc.cmp_sites), %{acc | cmp_sites: acc.cmp_sites + 1}}
    end
  end

  defp walk({:call, _anno, {:remote, _, {:atom, _, @probe_module}, _}, _args} = probe, acc),
    do: {probe, acc}

  defp walk({:call, anno, callee, [_, _ | _] = args}, acc) do
    {[callee | args], acc} = walk([callee | args], acc)

    case call_entries(callee, args) do
      nil ->
        {{:call, anno, callee, args}, acc}

      :runtime ->
        {runtime_call(anno, callee, args, acc.cmp_sites), %{acc | cmp_sites: acc.cmp_sites + 1}}

      {index, literals, entries} ->
        acc = %{acc | tokens: tokens(literals, acc.tokens)}

        call = compare_call(anno, callee, args, index, entries, acc.cmp_sites)
        {call, %{acc | cmp_sites: acc.cmp_sites + length(entries)}}
    end
  end

  defp walk({:case, anno, expression, clauses}, acc) do
    {clauses, acc} = log_patterns(clauses, acc)
    walk_elements({:case, anno, expression, clauses}, acc)
  end

  defp walk({:fun, anno, {:clauses, clauses}}, acc) do
    {clauses, acc} = log_patterns(clauses, acc)
    walk_elements({:fun, anno, {:clauses, clauses}}, acc)
  end

  defp walk({:named_fun, anno, name, clauses}, acc) do
    {clauses, acc} = log_patterns(clauses, acc)
    walk_elements({:named_fun, anno, name, clauses}, acc)
  end

  defp walk({:receive, anno, clauses}, acc) do
    {clauses, acc} = log_patterns(clauses, acc)
    walk_elements({:receive, anno, clauses}, acc)
  end

  defp walk({:receive, anno, clauses, timeout, after_body}, acc) do
    {clauses, acc} = log_patterns(clauses, acc)
    walk_elements({:receive, anno, clauses, timeout, after_body}, acc)
  end

  # Catch clauses aren't logged: their pattern must stay a `Class:Reason:Stack` tuple.
  defp walk({:try, anno, body, of_clauses, catch_clauses, after_body}, acc) do
    {of_clauses, acc} = log_patterns(of_clauses, acc)
    walk_elements({:try, anno, body, of_clauses, catch_clauses, after_body}, acc)
  end

  defp walk({:match, anno, pattern, expression}, acc) do
    acc = %{acc | tokens: tokens(pattern, acc.tokens)}
    {expression, acc} = walk(expression, acc)

    entries = expected(pattern, [])
    pairs = repeated(for {name, {:term, path}} <- occurrences(pattern, []), do: {name, path})

    if entries == [] and pairs == [] do
      {{:match, anno, pattern, expression}, acc}
    else
      site = acc.cmp_sites
      var = {:var, anno, :"_ex_fuzz_match@#{site}"}

      logs =
        if(entries == [], do: [], else: [log_call(anno, site, var, abstract(entries, anno))]) ++
          for {{left, right}, index} <- Enum.with_index(pairs, site + length(entries)),
              do: log_paths(anno, index, var, left, right)

      match =
        {:block, anno, [{:match, anno, var, expression} | logs] ++ [{:match, anno, pattern, var}]}

      {match, %{acc | cmp_sites: site + length(entries) + length(pairs)}}
    end
  end

  # Comprehension filters that are guard tests run as guards, where an error means false: left as they are.
  defp walk({kind, anno, expression, qualifiers}, acc) when kind in [:lc, :bc, :mc] do
    {expression, acc} = walk(expression, acc)

    {qualifiers, acc} =
      Enum.map_reduce(qualifiers, acc, fn qualifier, acc ->
        if :erl_lint.is_guard_test(qualifier), do: {qualifier, acc}, else: walk(qualifier, acc)
      end)

    {{kind, anno, expression, qualifiers}, acc}
  end

  # Generators and `maybe` matches bind patterns: only their expressions are walked.
  defp walk({kind, anno, pattern, expression}, acc)
       when kind in [
              :generate,
              :b_generate,
              :m_generate,
              :generate_strict,
              :b_generate_strict,
              :m_generate_strict,
              :maybe_match
            ] do
    {expression, acc} = walk(expression, acc)
    {{kind, anno, pattern, expression}, acc}
  end

  defp walk(tuple, acc) when is_tuple(tuple), do: walk_elements(tuple, acc)
  defp walk(list, acc) when is_list(list), do: Enum.map_reduce(list, acc, &walk/2)
  defp walk(other, acc), do: {other, acc}

  defp walk_elements(tuple, acc) do
    {elements, acc} = tuple |> Tuple.to_list() |> walk(acc)
    {List.to_tuple(elements), acc}
  end

  # In each clause, log each argument against what all the clauses compare it with, like a `switch`
  # logs its value against every case: a site per comparison, shared by the clauses.
  defp log_patterns([{:clause, anno, patterns, _guards, _body} | _] = clauses, acc) do
    base = acc.cmp_sites

    {logged, acc} =
      patterns
      |> Enum.with_index()
      |> Enum.flat_map_reduce(acc, fn {_pattern, position}, acc ->
        case Enum.flat_map(clauses, &clause_entries(&1, position)) do
          [] ->
            {[], acc}

          entries ->
            {call, function} = hoist(anno, acc.cmp_sites, entries)

            {[{position, acc.cmp_sites, call}],
             %{
               acc
               | cmp_sites: acc.cmp_sites + length(entries),
                 hoisted: [function | acc.hoisted]
             }}
        end
      end)

    # Pairs of places the clauses compare with each other, a site each.
    {pairs, acc} =
      clauses
      |> Enum.flat_map(&clause_pairs/1)
      |> Enum.map_reduce(acc, fn pair, acc ->
        {{acc.cmp_sites, pair}, %{acc | cmp_sites: acc.cmp_sites + 1}}
      end)

    {Enum.map(clauses, &log_clause(&1, base, logged, pairs)), acc}
  end

  defp log_patterns([], acc), do: {[], acc}

  defp log_clause({:clause, anno, patterns, guards, body}, base, logged, pairs) do
    positions =
      Enum.uniq(
        for({position, _site, _entries} <- logged, do: position) ++
          for(
            {_site, {{left, _}, {right, _}}} <- pairs,
            position <- [left, right],
            do: position
          )
      )

    {patterns, vars} =
      Enum.reduce(positions, {patterns, %{}}, fn position, {patterns, vars} ->
        {pattern, var} = bind(Enum.at(patterns, position), "#{base}_#{position}")
        {List.replace_at(patterns, position, pattern), Map.put(vars, position, var)}
      end)

    logs =
      for({position, site, entries} <- logged, do: log_call(anno, site, vars[position], entries)) ++
        for({site, pair} <- pairs, do: pair_call(anno, site, vars, pair))

    {:clause, anno, patterns, guards, logs ++ body}
  end

  # A pair within one argument is logged against it, and across two against a tuple of both.
  defp pair_call(anno, site, vars, {{position, left}, {position, right}}),
    do: log_paths(anno, site, vars[position], left, right)

  defp pair_call(anno, site, vars, {{left, left_path}, {right, right_path}}) do
    both = {:tuple, anno, [vars[left], vars[right]]}
    log_paths(anno, site, both, [0 | left_path], [1 | right_path])
  end

  # What a clause compares its argument at `position` with: its
  # pattern, then its guards' comparisons of what the pattern binds.
  defp clause_entries({:clause, _anno, patterns, guards, _body}, position) do
    pattern = Enum.at(patterns, position)
    expected(pattern, []) ++ guard_entries(guards, bound(pattern, []))
  end

  # Comparisons of a bound variable with a literal, anywhere in `guards`.
  defp guard_entries({:op, _anno, op, left, right}, bound) when op in @comparisons do
    case {left, right} do
      {{:var, _, name}, literal} -> guard_entry(bound[name], literal)
      {literal, {:var, _, name}} -> guard_entry(bound[name], literal)
      _ -> []
    end
  end

  defp guard_entries(
         {:call, _anno, {:remote, _, {:atom, _, :erlang}, {:atom, _, :is_map_key}},
          [key, {:var, _, name}]},
         bound
       ),
       do: guard_entry(bound[name], key)

  defp guard_entries(tuple, bound) when is_tuple(tuple),
    do: guard_entries(Tuple.to_list(tuple), bound)

  defp guard_entries(list, bound) when is_list(list),
    do: Enum.flat_map(list, &guard_entries(&1, bound))

  defp guard_entries(_other, _bound), do: []

  defp guard_entry(nil, _literal), do: []

  defp guard_entry(where, literal) do
    with true <- constant?(literal), {:ok, value} <- value(literal) do
      guard_entry_for(where, value)
    else
      _ -> []
    end
  end

  defp guard_entry_for({:term, path}, bytes) when is_binary(bytes) and byte_size(bytes) >= 2,
    do: [{path, bytes}]

  defp guard_entry_for({:term, path}, n) when is_number(n), do: [{path, n}]

  defp guard_entry_for({:segment, path, offset, _bits, types}, bytes)
       when is_binary(bytes) and byte_size(bytes) >= 2 do
    if Enum.any?(types, &(&1 in [:binary, :bytes])), do: [{path, offset, bytes}], else: []
  end

  # An integer segment's bytes, as the segment encodes them.
  defp guard_entry_for({:segment, path, offset, bits, types}, n)
       when is_integer(n) and rem(bits, 8) == 0 and bits > 8 and bits <= 64 do
    cond do
      Enum.any?(types, &(&1 in [:binary, :bytes, :float])) -> []
      :little in types -> [{path, offset, <<n::size(bits)-little>>}]
      :native in types -> [{path, offset, <<n::size(bits)-native>>}]
      true -> [{path, offset, <<n::size(bits)>>}]
    end
  end

  defp guard_entry_for(_where, _value), do: []

  # Where `pattern` binds each variable: its first occurrence.
  defp bound(pattern, path) do
    pattern |> occurrences(path) |> Enum.reverse() |> Map.new()
  end

  # Each variable `pattern` binds, from `path`, as often as it occurs: `{:term, path}`, or
  # `{:segment, path, offset, bits, types}` for a binary segment at a fixed byte offset.
  defp occurrences({:var, _anno, :_}, _path), do: []
  defp occurrences({:var, _anno, name}, path), do: [{name, {:term, path}}]

  defp occurrences({:match, _anno, left, right}, path),
    do: occurrences(left, path) ++ occurrences(right, path)

  defp occurrences({:tuple, _anno, elements}, path) do
    elements
    |> Enum.with_index()
    |> Enum.flat_map(fn {element, index} -> occurrences(element, path ++ [index]) end)
  end

  defp occurrences({:cons, _anno, _head, _tail} = list, path),
    do: occurrence_elements(list, path, 0)

  defp occurrences({:map, _anno, fields}, path) do
    Enum.flat_map(fields, fn
      {:map_field_exact, _anno, key, value} ->
        with true <- constant?(key), {:ok, key} <- value(key) do
          occurrences(value, path ++ [key])
        else
          _ -> []
        end

      _field ->
        []
    end)
  end

  defp occurrences({:bin, _anno, elements}, path) do
    {_bits, found} =
      Enum.reduce_while(elements, {0, []}, fn element, {bits, found} ->
        case segment_bits(element) do
          nil -> {:halt, {bits, found}}
          size -> {:cont, {bits + size, found ++ segment_occurrence(element, path, bits, size)}}
        end
      end)

    found
  end

  defp occurrences(_pattern, _path), do: []

  defp occurrence_elements({:cons, _anno, head, tail}, path, index),
    do: occurrences(head, path ++ [index]) ++ occurrence_elements(tail, path, index + 1)

  defp occurrence_elements(_tail, _path, _index), do: []

  defp segment_occurrence({:bin_element, _anno, {:var, _, name}, _size, types}, path, bits, size)
       when name != :_ and rem(bits, 8) == 0 do
    types = if types == :default, do: [], else: types
    [{name, {:segment, path, div(bits, 8), size, types}}]
  end

  defp segment_occurrence(_element, _path, _bits, _size), do: []

  # Pairs of places compared with each other: each later occurrence of a variable with its first.
  defp repeated(places) do
    {pairs, _first} =
      Enum.reduce(places, {[], %{}}, fn {name, place}, {pairs, first} ->
        case first do
          %{^name => first_place} -> {[{first_place, place} | pairs], first}
          _ -> {pairs, Map.put(first, name, place)}
        end
      end)

    Enum.reverse(pairs)
  end

  # Guard comparisons of two variables, as their names.
  defp guard_pairs({:op, _anno, op, {:var, _, left}, {:var, _, right}}, pairs)
       when op in @comparisons,
       do: [{left, right} | pairs]

  defp guard_pairs(tuple, pairs) when is_tuple(tuple),
    do: guard_pairs(Tuple.to_list(tuple), pairs)

  defp guard_pairs(list, pairs) when is_list(list), do: Enum.reduce(list, pairs, &guard_pairs/2)
  defp guard_pairs(_other, pairs), do: pairs

  # What a clause compares with each other, as pairs of `{position, path}`: a variable
  # its patterns repeat, and its guards' comparisons of two variables they bind.
  defp clause_pairs({:clause, _anno, patterns, guards, _body}) do
    places =
      for {pattern, position} <- Enum.with_index(patterns),
          {name, {:term, path}} <- occurrences(pattern, []),
          do: {name, {position, path}}

    first = places |> Enum.reverse() |> Map.new()

    guarded =
      for {left, right} <- guards |> guard_pairs([]) |> Enum.reverse(),
          Map.has_key?(first, left) and Map.has_key?(first, right),
          do: {first[left], first[right]}

    repeated(places) ++ guarded
  end

  # `pattern` and a variable bound to what it matches: its own, or a fresh one.
  defp bind({:var, anno, :_}, id), do: {fresh_var(anno, id), fresh_var(anno, id)}
  defp bind({:var, _anno, _name} = var, _id), do: {var, var}

  defp bind(pattern, id) do
    var = fresh_var(elem(pattern, 1), id)
    {{:match, elem(pattern, 1), pattern, var}, var}
  end

  defp fresh_var(anno, id), do: {:var, anno, :"_ex_fuzz_arg@#{id}"}

  # What `pattern` compares the term at `path` with, as comparison probe entries:
  # constant binaries in full, runs of literal segments at fixed offsets, map keys and
  # integers. Binaries of a single byte are left out: they already get a clause each.
  defp expected({:bin, _anno, _elements} = bin, path) do
    if constant?(bin) do
      case value(bin) do
        {:ok, bytes} when is_binary(bytes) and byte_size(bytes) >= 2 -> [{path, bytes}]
        _ -> []
      end
    else
      for {offset, bytes} <- pattern_literals(bin), do: {path, offset, bytes}
    end
  end

  defp expected({:map, _anno, fields}, path) do
    Enum.flat_map(fields, fn
      {:map_field_exact, _anno, key, value} ->
        with true <- constant?(key), {:ok, key} <- value(key) do
          path_keys(path, [key]) ++ expected(value, path ++ [key])
        else
          _ -> []
        end

      _field ->
        []
    end)
  end

  defp expected({:tuple, _anno, elements}, path) do
    elements
    |> Enum.with_index()
    |> Enum.flat_map(fn {element, index} -> expected(element, path ++ [index]) end)
  end

  defp expected({:cons, _anno, _head, _tail} = list, path), do: expected_elements(list, path, 0)

  defp expected({:match, _anno, left, right}, path),
    do: expected(left, path) ++ expected(right, path)

  defp expected({:integer, _anno, n}, path), do: [{path, n}]
  defp expected({:float, _anno, x}, path), do: [{path, x}]
  defp expected(_pattern, _path), do: []

  defp expected_elements({:cons, _anno, head, tail}, path, index),
    do: expected(head, path ++ [index]) ++ expected_elements(tail, path, index + 1)

  defp expected_elements(_tail, _path, _index), do: []

  # The runs of literal segments a binary pattern matches at fixed byte
  # offsets, at least 2 bytes each, up to the first segment of unknown size.
  defp pattern_literals({:bin, anno, elements}) do
    {_bits, run, found} =
      Enum.reduce_while(elements, {0, nil, []}, fn element, {bits, run, found} ->
        case segment_bits(element) do
          nil ->
            {:halt, {bits, run, found}}

          size ->
            {:cont, next_segment(element, bits, size, run, found, anno)}
        end
      end)

    Enum.reverse(add_run(run, anno, found))
  end

  defp next_segment(element, bits, size, run, found, anno) do
    if literal_segment?(element) do
      {bits + size, extend_run(run, bits, element), found}
    else
      {bits + size, nil, add_run(run, anno, found)}
    end
  end

  defp extend_run(nil, bits, element), do: {bits, [element]}
  defp extend_run({start, elements}, _bits, element), do: {start, [element | elements]}

  defp add_run(nil, _anno, found), do: found

  defp add_run({start, elements}, anno, found) do
    case value({:bin, anno, Enum.reverse(elements)}) do
      {:ok, bytes} when rem(start, 8) == 0 and is_binary(bytes) and byte_size(bytes) >= 2 ->
        [{div(start, 8), bytes} | found]

      _ ->
        found
    end
  end

  # A segment's size in bits, if it's known at compile time.
  defp segment_bits({:bin_element, anno, _value, size, types} = element) do
    types = if types == :default, do: [], else: types

    cond do
      literal_segment?(element) ->
        case value({:bin, anno, [element]}) do
          {:ok, bits} -> bit_size(bits)
          :error -> nil
        end

      Enum.any?(types, &(&1 in [:utf8, :utf16, :utf32])) ->
        nil

      true ->
        sized_bits(size, types)
    end
  end

  defp sized_bits(:default, types) do
    cond do
      Enum.any?(types, &(&1 in [:binary, :bytes, :bits, :bitstring])) -> nil
      :float in types -> 64
      true -> 8
    end
  end

  defp sized_bits({:integer, _anno, size}, types), do: size * unit(types)
  defp sized_bits(_size, _types), do: nil

  defp unit(types) do
    Enum.find_value(types, fn
      {:unit, unit} -> unit
      _type -> nil
    end) || if(Enum.any?(types, &(&1 in [:binary, :bytes])), do: 8, else: 1)
  end

  # What a call to a compare function compares: its first two arguments (`:runtime`),
  # or one with the other's literals (`{position, literals, entries}`).
  defp call_entries(callee, [first, second | _]) do
    if compare_function?(callee) do
      case {literals(first), literals(second)} do
        {nil, [_ | _] = literals} -> literal_call(callee, 0, literals)
        {[_ | _] = literals, nil} -> literal_call(callee, 1, literals)
        {nil, nil} -> :runtime
        _ -> nil
      end
    end
  end

  defp literal_call(callee, index, literals) do
    case literal_entries(callee, index, literals) do
      [] -> nil
      entries -> {index, literals, entries}
    end
  end

  # The literals an argument holds: itself when constant, or the
  # keys of a map whose keys all are, like a table of strings in C.
  defp literals({:map, _anno, [_ | _] = fields}) do
    keys = for {:map_field_assoc, _anno, key, _value} <- fields, do: key
    if length(keys) == length(fields) and Enum.all?(keys, &constant?/1), do: keys
  end

  defp literals(argument), do: if(constant?(argument), do: [argument])

  defp literal_entries(callee, index, literals) do
    values = for literal <- literals, {:ok, value} <- [value(literal)], do: value

    # Only binaries of 2+ bytes: atoms aren't input bytes, and single bytes cost more than they find.
    bytes =
      for bytes <- Enum.flat_map(values, &List.wrap/1),
          is_binary(bytes),
          byte_size(bytes) >= 2,
          do: bytes

    case {callee, index, values} do
      {{:remote, _, {:atom, _, Kernel}, {:atom, _, :get_in}}, 0, [path]} when is_list(path) ->
        path_keys([], path)

      {{:remote, _, {:atom, _, module}, {:atom, _, function}}, 0, _values}
      when {module, function} in @suffix_functions ->
        for bytes <- bytes, do: {[], -byte_size(bytes), bytes}

      _ ->
        for bytes <- bytes, do: {[], 0, bytes}
    end
  end

  defp compare_function?({:remote, _, {:atom, _, module}, {:atom, _, function}}),
    do: {module, function} in @compare_functions

  defp compare_function?(_callee), do: false

  # Each key of `keys` worth logging, with the path to it: `path` and the keys before it.
  defp path_keys(path, keys) do
    {logged, _path} =
      Enum.reduce(keys, {[], path}, fn key, {logged, path} ->
        logged =
          if is_binary(key) and byte_size(key) >= 2, do: [{path, key} | logged], else: logged

        {logged, path ++ [key]}
      end)

    Enum.reverse(logged)
  end

  # Add each run of literal segments in the binaries of `term`.
  defp tokens({:bin, anno, elements}, tokens) do
    elements
    |> Enum.chunk_by(&literal_segment?/1)
    |> Enum.filter(&literal_segment?(hd(&1)))
    |> Enum.reduce(tokens, fn run, tokens ->
      # Skip too short and truncate too long (like LibAFL's autotokens).
      case value({:bin, anno, run}) do
        {:ok, bytes} when is_binary(bytes) and byte_size(bytes) >= 3 ->
          [binary_slice(bytes, 0, 32) | tokens]

        _ ->
          tokens
      end
    end)
  end

  defp tokens({:op, _anno, op, left, right}, tokens) when op in @comparisons,
    do: tokens([left, right], number_tokens(op, left, right, tokens))

  # A number matched against.
  defp tokens({:integer, _anno, n}, tokens), do: integer_tokens(:==, n, tokens)
  defp tokens({:float, _anno, x}, tokens), do: float_tokens(x, tokens)

  defp tokens(tuple, tokens) when is_tuple(tuple), do: tokens(Tuple.to_list(tuple), tokens)
  defp tokens(list, tokens) when is_list(list), do: Enum.reduce(list, tokens, &tokens/2)
  defp tokens(_other, tokens), do: tokens

  # Add a number compared against, as integer or float tokens.
  defp number_tokens(op, _left, {:integer, _anno, n}, tokens), do: integer_tokens(op, n, tokens)

  defp number_tokens(op, {:integer, _anno, n}, _right, tokens),
    do: integer_tokens(flip(op), n, tokens)

  defp number_tokens(_op, _left, {:float, _anno, x}, tokens), do: float_tokens(x, tokens)
  defp number_tokens(_op, {:float, _anno, x}, _right, tokens), do: float_tokens(x, tokens)
  defp number_tokens(_op, _left, _right, tokens), do: tokens

  defp integer_tokens(op, n, tokens) do
    for value <- [n | neighbor(op, n)],
        size <- sizes(n),
        # Both byte orders, as the comparison doesn't say how the input was decoded.
        token <- [<<value::size(size)>>, <<value::size(size)-little>>],
        reduce: tokens,
        do: (tokens -> [token | tokens])
  end

  # 4 or 8 bytes, skipping small values (like LibAFL's autotokens).
  defp sizes(n) when n > 0x10000 and n < 0xFFFFFFFF, do: [32]
  defp sizes(n) when n > 0x100000001 and n < 0xFFFFFFFFFFFFFFFF, do: [64]
  defp sizes(n) when n < -0x10000 and n >= -0x80000000, do: [32, 64]
  defp sizes(n) when n < -0x80000000 and n >= -0x8000000000000000, do: [64]
  defp sizes(_n), do: []

  defp float_tokens(x, tokens) when x == 0, do: tokens
  defp float_tokens(x, tokens), do: [<<x::float-little>>, <<x::float>> | tokens]

  defp neighbor(op, n) when op in [:>, :"=<"] and Bitwise.band(n, 0xFFFF) != 0xFFFE, do: [n + 1]
  defp neighbor(op, n) when op in [:<, :>=] and Bitwise.band(n, 0xFFFF) != 1, do: [n - 1]
  defp neighbor(_op, _n), do: []

  # The same comparison with its operands swapped.
  defp flip(:<), do: :>
  defp flip(:>), do: :<
  defp flip(:"=<"), do: :>=
  defp flip(:>=), do: :"=<"
  defp flip(op), do: op

  # Literals, and tuples, lists and binaries of literals.
  defp constant?({kind, _anno, _value}) when kind in [:atom, :integer, :float, :char, :string],
    do: true

  defp constant?({nil, _anno}), do: true
  defp constant?({:tuple, _anno, elements}), do: Enum.all?(elements, &constant?/1)
  defp constant?({:cons, _anno, head, tail}), do: constant?(head) and constant?(tail)

  # A segment's size can be an expression too: `<<1::size(n)>>` isn't constant.
  defp constant?({:bin, _anno, elements}), do: Enum.all?(elements, &literal_segment?/1)
  defp constant?(_expression), do: false

  defp literal_segment?({:bin_element, _anno, value, size, _type}),
    do: constant?(value) and (size == :default or constant?(size))

  # A constant's value, or `:error` when it can't be built, like `<<16#D800/utf8>>`.
  defp value(constant) do
    {:value, value, _bindings} = :erl_eval.expr(constant, [])
    {:ok, value}
  rescue
    _ -> :error
  end

  # A call to the coverage probe, recording `id`, with any `args` after it.
  defp hit_call(anno, id, args \\ []) do
    {:call, anno,
     {:remote, anno, {:atom, anno, @probe_module}, {:atom, anno, @coverage_hit_function}},
     [{:integer, anno, id} | args]}
  end

  # A comparison that logs its operands at `site` first.
  defp compare(anno, op, left, right, site) do
    left_var = {:var, anno, :"_ex_fuzz_left@#{site}"}
    right_var = {:var, anno, :"_ex_fuzz_right@#{site}"}

    {function, first, second} =
      cond do
        constant?(left) -> {@cmp_const_function, left_var, right_var}
        constant?(right) -> {@cmp_const_function, right_var, left_var}
        true -> {@cmp_pair_function, left_var, right_var}
      end

    {:block, anno,
     [
       {:match, anno, left_var, left},
       {:match, anno, right_var, right},
       log_pair(anno, function, site, first, second),
       {:op, anno, op, left_var, right_var}
     ]}
  end

  # A call that logs its first two arguments at `site` first, each evaluated once.
  defp runtime_call(anno, callee, [first, second | rest], site) do
    left = {:var, anno, :"_ex_fuzz_left@#{site}"}
    right = {:var, anno, :"_ex_fuzz_right@#{site}"}

    {:block, anno,
     [
       {:match, anno, left, first},
       {:match, anno, right, second},
       log_pair(anno, @cmp_pair_function, site, left, right),
       {:call, anno, callee, [left, right | rest]}
     ]}
  end

  # A call that logs its argument at `index` at `site` first, the arguments up to it evaluated once, in order.
  defp compare_call(anno, callee, args, index, entries, site) do
    {held, rest} = Enum.split(args, index + 1)
    vars = for i <- 0..index, do: {:var, anno, :"_ex_fuzz_call@#{site}_#{i}"}

    {:block, anno,
     Enum.zip_with(vars, held, &{:match, anno, &1, &2}) ++
       [
         log_call(anno, site, List.last(vars), abstract(entries, anno)),
         {:call, anno, callee, vars ++ rest}
       ]}
  end

  # A call to the comparison probe `function`, logging `left` and `right` at `site`.
  defp log_pair(anno, function, site, left, right) do
    {:call, anno, {:remote, anno, {:atom, anno, @probe_module}, {:atom, anno, function}},
     [{:integer, anno, site}, left, right]}
  end

  # A call to the comparison probe, logging the values at paths `left` and `right` in `term` at `site`.
  defp log_paths(anno, site, term, left, right) do
    {:call, anno,
     {:remote, anno, {:atom, anno, @probe_module}, {:atom, anno, @cmp_paths_function}},
     [{:integer, anno, site}, term, abstract(left, anno), abstract(right, anno)]}
  end

  # A call to the comparison probe, logging `var` against `entries` at sites `site` onwards.
  defp log_call(anno, site, var, entries) do
    {:call, anno,
     {:remote, anno, {:atom, anno, @probe_module}, {:atom, anno, @cmp_expected_function}},
     [{:integer, anno, site}, var, entries]}
  end

  # A function returning `entries`, so the clauses of a long clause list
  # share them instead of each compiling its own copy, and a call to it.
  defp hoist(anno, site, entries) do
    name = :"__ex_fuzz_expected@#{site}"
    function = {:function, anno, name, 0, [{:clause, anno, [], [], [abstract(entries, anno)]}]}
    {{:call, anno, {:atom, anno, name}, []}, function}
  end

  defp abstract(term, anno), do: :erl_parse.abstract(term, location: :erl_anno.location(anno))
end
