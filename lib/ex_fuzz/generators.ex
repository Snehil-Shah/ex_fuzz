defmodule ExFuzz.Generators do
  @moduledoc """
  Generators of fuzz test inputs.
  """

  defstruct [:type, :opts]

  @typedoc "A generator of values of type `value`."
  @opaque t(_value) :: %__MODULE__{type: module(), opts: term()}

  @int64 -0x8000_0000_0000_0000..0x7FFF_FFFF_FFFF_FFFF
  @max_float 1.797_693_134_862_315_7e308

  @doc "Generates binaries."
  @spec binary() :: t(binary())
  def binary, do: %__MODULE__{type: ExFuzz.Generators.Binary}

  @doc """
  Generates strings of a given `kind`.

  `kind` can be:

    * `:utf8` (default) - valid strings (`String.valid?/1` returns `true`).
    * `:ascii` - printable ASCII characters (`?\\s..?~`).
    * `:printable` - printable strings (`String.printable?/1` returns `true`).
    * `:alphanumeric` - alphanumeric characters (`?a..?z`, `?A..?Z`, `?0..?9`).
  """
  @spec string(:utf8 | :ascii | :printable | :alphanumeric) :: t(String.t())
  def string(kind \\ :utf8)

  def string(kind) when kind in [:utf8, :ascii, :printable, :alphanumeric],
    do: %__MODULE__{type: ExFuzz.Generators.String, opts: kind}

  def string(kind) do
    raise ArgumentError,
          "expected a string kind of :utf8, :ascii, :printable or :alphanumeric, got: #{inspect(kind)}"
  end

  @doc "Generates 64-bit integers."
  @spec integer() :: t(integer())
  def integer, do: integer(@int64)

  @doc "Generates 64-bit integers in `range`."
  @spec integer(Range.t()) :: t(integer())
  def integer(%Range{} = range) do
    if Range.size(range) == 0 or range.first not in @int64 or range.last not in @int64 do
      raise ArgumentError, "expected a 64-bit non-empty range, got: #{inspect(range)}"
    end

    %__MODULE__{type: ExFuzz.Generators.Integer, opts: range}
  end

  @doc """
  Generates floats according to the given `options`.

  ## Options

    * `:min` - (number) if present, the generated floats will be greater than or equal to this value.
    * `:max` - (number) if present, the generated floats will be less than or equal to this value.

  If neither of `:min` or `:max` is provided, then unbounded floats will be generated.
  """
  @spec float(min: number(), max: number()) :: t(float())
  def float(options \\ []) do
    options = Keyword.validate!(options, min: -@max_float, max: @max_float)

    case {options[:min], options[:max]} do
      {min, max}
      when is_number(min) and is_number(max) and min <= max and
             min >= -@max_float and max <= @max_float ->
        %__MODULE__{type: ExFuzz.Generators.Float, opts: {min / 1, max / 1}}

      {min, max} ->
        raise ArgumentError,
              "expected :min and :max to be numbers within the float range, " <>
                "with :min less than or equal to :max, " <>
                "got: #{inspect(min)} and #{inspect(max)}"
    end
  end

  @doc "Generates booleans."
  @spec boolean() :: t(boolean())
  def boolean, do: %__MODULE__{type: ExFuzz.Generators.Boolean}

  @doc false
  @spec __decode__(t(value), binary()) :: value when value: term()
  def __decode__(%__MODULE__{type: type, opts: opts}, bytes), do: type.decode(opts, bytes)

  @doc false
  @spec __encode__(t(term()), term()) :: {:ok, binary()} | :error
  def __encode__(%__MODULE__{type: type, opts: opts}, value), do: type.encode(opts, value)
end
