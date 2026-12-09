defmodule ExFuzz.Generators do
  @moduledoc """
  Generators for fuzz test inputs.

  Each `fuzz` input is drawn from a typed generator, like `data <- binary()`.

      fuzz "Jason never crashes",
           users <- list_of(fixed_map(%{"name" => string(), "age" => integer(0..120)}), max_length: 8) do
        assert Jason.decode!(Jason.encode!(users)) == users
      end
  """
  @moduledoc groups: ["Types", "Primitives", "Composites"]

  defstruct [:type, :params]

  @typedoc "A generator of type `value`."
  @opaque t(_value) :: %__MODULE__{type: primitive() | composite(), params: term()}

  @typep primitive :: module()
  @typep composite ::
           :tuple
           | :fixed_list
           | :fixed_map
           | :optional_map
           | :map_of
           | :member_of
           | :one_of
           | :list_of

  @int64 -0x8000_0000_0000_0000..0x7FFF_FFFF_FFFF_FFFF
  @max_float 1.797_693_134_862_315_7e308

  ## Primitives

  @doc """
  Generates binaries.

  ## Options

    * `:length` - sets the exact length of the generated binaries.
    * `:min_length` - sets the minimum length of the generated binaries.
      Ignored if `:length` is present.
    * `:max_length` - sets the maximum length of the generated binaries.
      Ignored if `:length` is present.

  If none of `:length`, `:min_length` or `:max_length` is provided, then binaries of unbounded length will be generated.

  ## Examples

      fuzz "UUID never crashes", raw <- binary(length: 16) do
        UUID.binary_to_string!(raw)
      end
  """
  @doc group: "Primitives"
  @spec binary(
          length: non_neg_integer(),
          min_length: non_neg_integer(),
          max_length: non_neg_integer()
        ) :: t(binary())
  def binary(opts \\ []),
    do: %__MODULE__{type: ExFuzz.Generators.Binary, params: lengths!(opts)}

  @doc """
  Generates strings of a given `kind`.

  `kind` can be:

    * `:utf8` (default) - valid strings (`String.valid?/1` returns `true`).
    * `:ascii` - printable ASCII characters (`?\\s..?~`).
    * `:printable` - printable strings (`String.printable?/1` returns `true`).
    * `:alphanumeric` - alphanumeric characters (`?a..?z`, `?A..?Z`, `?0..?9`).

  ## Options

    * `:length` - sets the exact length of the generated strings,
      in Unicode codepoints.
    * `:min_length` - sets the minimum length of the generated strings,
      in Unicode codepoints. Ignored if `:length` is present.
    * `:max_length` - sets the maximum length of the generated strings,
      in Unicode codepoints. Ignored if `:length` is present.

  If none of `:length`, `:min_length` or `:max_length` is provided, then strings of unbounded length will be generated.

  ## Examples

      fuzz "UUID never crashes", uuid <- string(:ascii, max_length: 45) do
        UUID.info(uuid)
      end
  """
  @doc group: "Primitives"
  @spec string(:utf8 | :ascii | :printable | :alphanumeric,
          length: non_neg_integer(),
          min_length: non_neg_integer(),
          max_length: non_neg_integer()
        ) :: t(String.t())
  def string(kind \\ :utf8, opts \\ [])

  def string(kind, opts) when kind in [:utf8, :ascii, :printable, :alphanumeric] do
    {min, max} = lengths!(opts)
    %__MODULE__{type: ExFuzz.Generators.String, params: {kind, min, max}}
  end

  def string(kind, _opts) do
    raise ArgumentError,
          "expected a string kind of :utf8, :ascii, :printable or :alphanumeric, got: #{inspect(kind)}"
  end

  @doc """
  Generates 64-bit integers.

  ## Examples

      fuzz "Jason never crashes", n <- integer() do
        assert Jason.decode!(Integer.to_string(n)) == n
      end
  """
  @doc group: "Primitives"
  @spec integer() :: t(integer())
  def integer, do: integer(@int64)

  @doc """
  Generates 64-bit integers in `range`.

  ## Examples

      fuzz "Statistex never crashes",
           samples <- list_of(integer(0..1_000), min_length: 1, max_length: 32),
           percentile <- integer(1..99) do
        Statistex.percentiles(samples, percentile)
      end
  """
  @doc group: "Primitives"
  @spec integer(Range.t()) :: t(integer())
  def integer(%Range{} = range) do
    if Range.size(range) == 0 or range.first not in @int64 or range.last not in @int64 do
      raise ArgumentError, "expected a 64-bit non-empty range, got: #{inspect(range)}"
    end

    %__MODULE__{type: ExFuzz.Generators.Integer, params: range}
  end

  @doc """
  Generates positive 64-bit integers.

  ## Examples

      fuzz "Jason never crashes", n <- positive_integer() do
        assert Jason.decode!(Integer.to_string(n)) == n
      end
  """
  @doc group: "Primitives"
  @spec positive_integer() :: t(pos_integer())
  def positive_integer, do: integer(1..@int64.last)

  @doc """
  Generates non-negative 64-bit integers.

  ## Examples

      fuzz "Jason never crashes", n <- non_negative_integer() do
        assert Jason.decode!(Jason.encode!(n)) == n
      end
  """
  @doc group: "Primitives"
  @spec non_negative_integer() :: t(non_neg_integer())
  def non_negative_integer, do: integer(0..@int64.last)

  @doc """
  Generates bytes.

  ## Examples

      fuzz "Jason never crashes", bytes <- list_of(byte(), max_length: 64) do
        Jason.decode(:erlang.list_to_binary(bytes))
      end
  """
  @doc group: "Primitives"
  @spec byte() :: t(0..255)
  def byte, do: integer(0..255)

  @doc """
  Generates floats.

  ## Options

    * `:min` - if present, the generated floats will be greater than or equal to this value.
    * `:max` - if present, the generated floats will be less than or equal to this value.

  If neither of `:min` or `:max` is provided, then unbounded floats will be generated.

  ## Examples

      fuzz "Jason never crashes", x <- float(min: -1.0e9, max: 1.0e9) do
        assert Jason.decode!(Jason.encode!(x)) == x
      end
  """
  @doc group: "Primitives"
  @spec float(min: number(), max: number()) :: t(float())
  def float(opts \\ []) do
    opts = Keyword.validate!(opts, min: -@max_float, max: @max_float)

    for {name, value} <- opts,
        not is_number(value) or value < -@max_float or value > @max_float do
      raise ArgumentError,
            "expected #{inspect(name)} to be a number within the float range, got: #{inspect(value)}"
    end

    {min, max} = {opts[:min], opts[:max]}

    if min > max do
      raise ArgumentError, "expected :min to be at most :max, got: #{inspect(min: min, max: max)}"
    end

    %__MODULE__{type: ExFuzz.Generators.Float, params: {min / 1, max / 1}}
  end

  @doc """
  Generates booleans.

  ## Examples

      fuzz "Earmark never crashes", md <- string(), gfm <- boolean() do
        EarmarkParser.as_ast(md, gfm: gfm)
      end
  """
  @doc group: "Primitives"
  @spec boolean() :: t(boolean())
  def boolean, do: %__MODULE__{type: ExFuzz.Generators.Boolean}

  @doc """
  Generates `value`.

  `value` must be a literal such as an atom, a number, a binary, or a list, tuple or map of them.

  ## Examples

      fuzz "Jason never crashes", value <- one_of([integer(), string(), constant(nil)]) do
        assert Jason.decode!(Jason.encode!(value)) == value
      end
  """
  @doc group: "Primitives"
  @spec constant(value) :: t(value) when value: term()
  def constant(value) do
    if not literal?(value) do
      raise ArgumentError, "expected a literal, got: #{inspect(value)}"
    end

    %__MODULE__{type: ExFuzz.Generators.Constant, params: value}
  end

  ## Composites

  @doc """
  Generates tuples where each element is taken out of the
  corresponding generator in the `generators` tuple.

  ## Examples

      fuzz "Earmark never crashes", {md, gfm} <- tuple({string(), boolean()}) do
        EarmarkParser.as_ast(md, gfm: gfm)
      end
  """
  @doc group: "Composites"
  @spec tuple(tuple()) :: t(tuple())
  def tuple(generators) when is_tuple(generators) do
    generators!(Tuple.to_list(generators), generators)
    %__MODULE__{type: :tuple, params: Tuple.to_list(generators)}
  end

  @doc """
  Generates lists where each element is taken out of the
  corresponding generator in the `generators` list.

  ## Examples

      fuzz "Jason never crashes", row <- fixed_list([string(), integer(), boolean()]) do
        assert Jason.decode!(Jason.encode!(row)) == row
      end
  """
  @doc group: "Composites"
  @spec fixed_list([t(term())]) :: t([term()])
  def fixed_list(generators) when is_list(generators) do
    generators!(generators, generators)
    %__MODULE__{type: :fixed_list, params: generators}
  end

  @doc """
  Generates lists where each value is generated by the given `generator`.

  ## Options

    * `:length` - sets the exact length of the generated lists.
    * `:min_length` - sets the minimum length of the generated lists.
      Ignored if `:length` is present.
    * `:max_length` - sets the maximum length of the generated lists.
      Ignored if `:length` is present.

  Either `:length` or `:max_length` is required.

  ## Examples

      fuzz "Statistex never crashes", samples <- list_of(float(), min_length: 1, max_length: 32) do
        Statistex.statistics(samples)
      end
  """
  @doc group: "Composites"
  @spec list_of(t(value),
          length: non_neg_integer(),
          min_length: non_neg_integer(),
          max_length: non_neg_integer()
        ) :: t([value])
        when value: term()
  def list_of(generator, opts \\ []) do
    generators!([generator], generator)

    case lengths!(opts) do
      {_min, :infinity} ->
        raise ArgumentError, "expected :max_length or :length, got: #{inspect(opts)}"

      {min, max} ->
        %__MODULE__{type: :list_of, params: {generator, min, max}}
    end
  end

  @doc """
  Generates maps with fixed keys and generated values.

  `generators` is a map or keyword list of `fixed_key => generator` pairs.
  Maps generated by this generator will have the same keys as `generators` and
  values generated by the generator under those keys. Keys must be literals
  such as atoms, numbers, binaries, and lists, tuples and maps of them.

  ## Examples

      fuzz "Jason never crashes", user <- fixed_map(%{"name" => string(), "age" => integer()}) do
        assert Jason.decode!(Jason.encode!(user)) == user
      end
  """
  @doc group: "Composites"
  @spec fixed_map(map() | keyword()) :: t(map())
  def fixed_map(generators) when is_map(generators) or is_list(generators) do
    {keys, values} = generators |> Enum.sort() |> Enum.unzip()
    generators!(values, generators)

    if not Enum.all?(keys, &literal?/1) do
      raise ArgumentError,
            "expected literal keys, got: #{inspect(generators)}"
    end

    %__MODULE__{type: :fixed_map, params: {keys, values}}
  end

  @doc """
  Generates maps with fixed but optional keys and generated values.

  `generators` is a map or keyword list of `fixed_key => generator` pairs. Maps
  generated by this generator will have a subset of the keys of `generators`
  and values generated by the generator under those keys. Keys must be literals
  such as atoms, numbers, binaries, and lists, tuples and maps of them.

  By default, all keys are optional. Use `optional_keys` to list exactly
  which keys are optional, for a map of optional and required keys.

  ## Examples

      fuzz "Jason never crashes", user <- optional_map(%{"name" => string(), "age" => integer()}, ["age"]) do
        assert Jason.decode!(Jason.encode!(user)) == user
      end
  """
  @doc group: "Composites"
  @spec optional_map(map() | keyword(), [term()] | nil) :: t(map())
  def optional_map(generators, optional_keys \\ nil)
      when is_map(generators) or is_list(generators) do
    %__MODULE__{params: {keys, values}} = fixed_map(generators)
    optional_keys = optional_keys || keys

    if not is_list(optional_keys) or not Enum.all?(optional_keys, &(&1 in keys)) do
      raise ArgumentError,
            "expected optional keys out of #{inspect(keys)}, got: #{inspect(optional_keys)}"
    end

    optional = Enum.map(keys, &(&1 in optional_keys))
    %__MODULE__{type: :optional_map, params: {keys, values, optional}}
  end

  @doc """
  Generates maps with keys from `key` and values from `value`.

  ## Options

    * `:max_length` (required) - sets the maximum number of entries of the generated maps.

  ## Examples

      fuzz "Jason never crashes", scores <- map_of(string(), integer(), max_length: 8) do
        assert Jason.decode!(Jason.encode!(scores)) == scores
      end
  """
  @doc group: "Composites"
  @spec map_of(t(key), t(value), max_length: non_neg_integer()) :: t(%{optional(key) => value})
        when key: term(), value: term()
  def map_of(key, value, opts \\ []) do
    opts = Keyword.validate!(opts, [:max_length])

    if not Keyword.has_key?(opts, :max_length) do
      raise ArgumentError, "expected :max_length, got: #{inspect(opts)}"
    end

    %__MODULE__{type: :map_of, params: list_of(tuple({key, value}), opts)}
  end

  @doc """
  Generates elements taken out of `enum`.

  `enum` must be a non-empty and finite enumerable of literals such as
  atoms, numbers, binaries, and lists, tuples and maps of them.

  ## Examples

      fuzz "UUID never crashes", name <- string(), ns <- member_of([:dns, :url, :oid]) do
        UUID.uuid3(ns, name)
      end
  """
  @doc group: "Composites"
  @spec member_of(Enumerable.t()) :: t(term())
  def member_of(enum) do
    values = Enum.to_list(enum)

    if values == [] or not Enum.all?(values, &literal?/1) do
      raise ArgumentError, "expected a non-empty enumerable of literals, got: #{inspect(enum)}"
    end

    %__MODULE__{type: :member_of, params: List.to_tuple(values)}
  end

  @doc """
  Generates values out of one of the given `generators`.

  ## Examples

      fuzz "Jason never crashes", value <- one_of([integer(), float(), string(), boolean()]) do
        assert Jason.decode!(Jason.encode!(value)) == value
      end
  """
  @doc group: "Composites"
  @spec one_of([t(value)]) :: t(value) when value: term()
  def one_of(generators) when is_list(generators) and generators != [] do
    generators!(generators, generators)
    %__MODULE__{type: :one_of, params: generators}
  end

  def one_of(generators),
    do:
      raise(ArgumentError, "expected a non-empty list of generators, got: #{inspect(generators)}")

  @doc """
  Generates values out of `generator`, or `nil`.

  ## Examples

      fuzz "Earmark never crashes", md <- nullable(string()) do
        EarmarkParser.as_ast(md || "")
      end
  """
  @doc group: "Composites"
  @spec nullable(t(value)) :: t(value | nil) when value: term()
  def nullable(generator) do
    generators!([generator], generator)
    one_of([generator, constant(nil)])
  end

  defp literal?(term) when is_binary(term) or is_number(term) or is_atom(term), do: true

  defp literal?(term) when is_list(term),
    do: not List.improper?(term) and Enum.all?(term, &literal?/1)

  defp literal?(term) when is_tuple(term), do: term |> Tuple.to_list() |> Enum.all?(&literal?/1)

  defp literal?(term) when is_map(term),
    do:
      term |> Map.to_list() |> Enum.all?(fn {key, value} -> literal?(key) and literal?(value) end)

  defp literal?(_term), do: false

  defp generators!(generators, given) do
    if not Enum.all?(generators, &is_struct(&1, __MODULE__)) do
      raise ArgumentError, "expected generators, got: #{inspect(given)}"
    end
  end

  defp lengths!(opts) do
    opts = Keyword.validate!(opts, [:length, :min_length, :max_length])

    for {name, value} <- opts, not is_integer(value) or value < 0 do
      raise ArgumentError,
            "expected #{inspect(name)} to be a non-negative integer, got: #{inspect(value)}"
    end

    {min, max} =
      case Keyword.fetch(opts, :length) do
        {:ok, length} -> {length, length}
        :error -> {Keyword.get(opts, :min_length, 0), Keyword.get(opts, :max_length, :infinity)}
      end

    if min > max do
      raise ArgumentError, "expected :min_length to be at most :max_length, got: #{inspect(opts)}"
    end

    {min, max}
  end

  # Whether an optional key is present, read from its presence part like a boolean.
  defp present([flag | parts]), do: {__decode__(boolean(), [flag]), parts}

  defp encode_optional(entries, value) do
    Enum.reduce_while(entries, {:ok, []}, fn {key, generator, optional?}, {:ok, acc} ->
      case optional_parts(generator, optional?, Map.fetch(value, key)) do
        {:ok, parts} -> {:cont, {:ok, acc ++ parts}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp optional_parts(generator, false, {:ok, value}), do: __encode__(generator, value)

  defp optional_parts(generator, true, {:ok, value}) do
    with {:ok, parts} <- __encode__(generator, value), do: {:ok, [<<1>> | parts]}
  end

  defp optional_parts(generator, true, :error), do: {:ok, [<<0>> | __default__(generator)]}

  # The selector of `index`, then every alternative's parts.
  defp one_of_parts(generators, index, own) do
    {:ok, [selector]} = __encode__(integer(0..(length(generators) - 1)), index)

    parts =
      generators
      |> Enum.with_index()
      |> Enum.flat_map(fn {generator, i} ->
        if i == index, do: own, else: __default__(generator)
      end)

    [selector | parts]
  end

  # The parts each generator takes.
  defp split(generators, parts) do
    {split, []} =
      Enum.map_reduce(generators, parts, fn generator, parts ->
        Enum.split(parts, __parts__(generator))
      end)

    split
  end

  defp decode_all(generators, parts),
    do: Enum.zip_with(generators, split(generators, parts), &__decode__/2)

  defp encode_all(generators, values) do
    Enum.reduce_while(Enum.zip(generators, values), {:ok, []}, fn {generator, value},
                                                                  {:ok, acc} ->
      case __encode__(generator, value) do
        {:ok, parts} -> {:cont, {:ok, acc ++ parts}}
        :error -> {:halt, :error}
      end
    end)
  end

  # The number of byte parts a generator reads its value from.
  @doc false
  @spec __parts__(t(term())) :: pos_integer()
  def __parts__(%__MODULE__{type: :tuple, params: generators}), do: parts(generators)
  def __parts__(%__MODULE__{type: :fixed_list, params: generators}), do: parts(generators)
  def __parts__(%__MODULE__{type: :fixed_map, params: {_keys, generators}}), do: parts(generators)
  # A presence part before each optional key's parts.
  def __parts__(%__MODULE__{type: :optional_map, params: {_keys, generators, optional}}),
    do: parts(generators) + Enum.count(optional, & &1)

  def __parts__(%__MODULE__{type: :map_of, params: pairs}), do: __parts__(pairs)
  # A selector, then every alternative's parts.
  def __parts__(%__MODULE__{type: :one_of, params: generators}), do: 1 + parts(generators)
  # A count, then a slot of parts per element, up to the maximum length.
  def __parts__(%__MODULE__{type: :list_of, params: {generator, _min, max}}),
    do: 1 + max * __parts__(generator)

  def __parts__(%__MODULE__{}), do: 1

  defp parts(generators), do: generators |> Enum.map(&__parts__/1) |> Enum.sum()

  @doc false
  @spec __decode__(t(value), [binary()]) :: value when value: term()
  def __decode__(%__MODULE__{type: :tuple, params: generators}, parts),
    do: generators |> decode_all(parts) |> List.to_tuple()

  def __decode__(%__MODULE__{type: :fixed_list, params: generators}, parts),
    do: decode_all(generators, parts)

  def __decode__(%__MODULE__{type: :fixed_map, params: {keys, generators}}, parts),
    do: keys |> Enum.zip(decode_all(generators, parts)) |> Map.new()

  def __decode__(%__MODULE__{type: :optional_map, params: {keys, generators, optional}}, parts) do
    {pairs, []} =
      [keys, generators, optional]
      |> Enum.zip()
      |> Enum.flat_map_reduce(parts, fn {key, generator, optional?}, parts ->
        {present?, parts} = if optional?, do: present(parts), else: {true, parts}
        {own, rest} = Enum.split(parts, __parts__(generator))
        {if(present?, do: [{key, __decode__(generator, own)}], else: []), rest}
      end)

    Map.new(pairs)
  end

  def __decode__(%__MODULE__{type: :map_of, params: pairs}, parts),
    do: pairs |> __decode__(parts) |> Map.new()

  # The element at the index the part gives.
  def __decode__(%__MODULE__{type: :member_of, params: values}, [part]),
    do: elem(values, __decode__(integer(0..(tuple_size(values) - 1)), [part]))

  def __decode__(%__MODULE__{type: :one_of, params: generators}, [selector | parts]) do
    index = __decode__(integer(0..(length(generators) - 1)), [selector])
    __decode__(Enum.at(generators, index), Enum.at(split(generators, parts), index))
  end

  # The count folds into the lengths, like an integer in a range.
  def __decode__(%__MODULE__{type: :list_of, params: {generator, min, max}}, [count | parts]) do
    count = __decode__(integer(min..max//1), [count])

    parts
    |> Enum.chunk_every(__parts__(generator))
    |> Enum.take(count)
    |> Enum.map(&__decode__(generator, &1))
  end

  def __decode__(%__MODULE__{type: type, params: params}, [bytes]), do: type.decode(params, bytes)

  @doc false
  @spec __encode__(t(term()), term()) :: {:ok, [binary()]} | :error
  def __encode__(%__MODULE__{type: :tuple, params: generators}, value)
      when is_tuple(value) and tuple_size(value) == length(generators),
      do: encode_all(generators, Tuple.to_list(value))

  def __encode__(%__MODULE__{type: :fixed_list, params: generators}, value)
      when is_list(value) and length(value) == length(generators),
      do: encode_all(generators, value)

  def __encode__(%__MODULE__{type: :fixed_map, params: {keys, generators}}, value)
      when is_map(value) and map_size(value) == length(keys) do
    if Enum.all?(keys, &is_map_key(value, &1)),
      do: encode_all(generators, Enum.map(keys, &Map.fetch!(value, &1))),
      else: :error
  end

  def __encode__(%__MODULE__{type: :member_of, params: values}, value) do
    case Enum.find_index(Tuple.to_list(values), &(&1 === value)) do
      nil -> :error
      index -> __encode__(integer(0..(tuple_size(values) - 1)), index)
    end
  end

  # The first alternative that can give the value, with the others' default parts.
  def __encode__(%__MODULE__{type: :one_of, params: generators}, value) do
    generators
    |> Enum.with_index()
    |> Enum.find_value(:error, fn {generator, index} ->
      case __encode__(generator, value) do
        {:ok, own} -> {:ok, one_of_parts(generators, index, own)}
        :error -> nil
      end
    end)
  end

  # The unused slots get the element's default parts.
  def __encode__(%__MODULE__{type: :list_of, params: {generator, min, max}}, value)
      when is_list(value) and length(value) >= min and length(value) <= max do
    with {:ok, parts} <- encode_all(List.duplicate(generator, length(value)), value) do
      {:ok, [count]} = __encode__(integer(min..max//1), length(value))
      unused = List.duplicate(__default__(generator), max - length(value))
      {:ok, [count | parts] ++ Enum.concat(unused)}
    end
  end

  # A missing optional key gets its value's default parts.
  def __encode__(%__MODULE__{type: :optional_map, params: {keys, generators, optional}}, value)
      when is_map(value) do
    required = for {key, false} <- Enum.zip(keys, optional), do: key

    if Enum.all?(required, &is_map_key(value, &1)) and Enum.all?(Map.keys(value), &(&1 in keys)),
      do: encode_optional(Enum.zip([keys, generators, optional]), value),
      else: :error
  end

  # Entries in key order, so a map always encodes the same way.
  def __encode__(%__MODULE__{type: :map_of, params: pairs}, value) when is_map(value),
    do: __encode__(pairs, value |> Map.to_list() |> Enum.sort())

  def __encode__(%__MODULE__{type: composite}, _value)
      when composite in [:tuple, :fixed_list, :fixed_map, :optional_map, :map_of, :list_of],
      do: :error

  def __encode__(%__MODULE__{type: type, params: params}, value) do
    case type.encode(params, value) do
      {:ok, bytes} -> {:ok, [bytes]}
      :error -> :error
    end
  end

  # What empty parts give, encoded.
  @doc false
  @spec __default__(t(term())) :: [binary()]
  def __default__(generator) do
    empty = List.duplicate("", __parts__(generator))
    {:ok, parts} = __encode__(generator, __decode__(generator, empty))
    parts
  end
end
