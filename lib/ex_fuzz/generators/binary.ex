defmodule ExFuzz.Generators.Binary do
  @moduledoc false

  # Binaries.

  @behaviour ExFuzz.Generators.Type

  @type params :: {min :: non_neg_integer(), max :: non_neg_integer() | :infinity}

  @impl true
  @spec decode(params(), binary()) :: binary()
  def decode({min, max}, bytes) do
    size = byte_size(bytes)

    cond do
      size > max -> binary_part(bytes, 0, max)
      size < min -> bytes <> :binary.copy(<<0>>, min - size)
      true -> bytes
    end
  end

  @impl true
  @spec encode(params(), term()) :: {:ok, binary()} | :error
  def encode({min, max}, value)
      when is_binary(value) and byte_size(value) >= min and byte_size(value) <= max,
      do: {:ok, value}

  def encode(_lengths, _value), do: :error
end
