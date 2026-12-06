defmodule ExFuzz.Generators.Integer do
  @moduledoc false

  # Integers in a range.

  @behaviour ExFuzz.Generators.Type

  @type params :: Range.t()

  # Takes the first 8 bytes, little-endian, zero-padded. Folds a value outside the range into it.
  @impl true
  @spec decode(params(), binary()) :: integer()
  def decode(range, bytes) do
    <<n::signed-little-64>> = binary_part(bytes <> <<0::64>>, 0, 8)
    if n in range, do: n, else: range.first + range.step * Integer.mod(n, Range.size(range))
  end

  @impl true
  @spec encode(params(), term()) :: {:ok, binary()} | :error
  def encode(range, n) when is_integer(n),
    do: if(n in range, do: {:ok, <<n::signed-little-64>>}, else: :error)

  def encode(_range, _n), do: :error
end
