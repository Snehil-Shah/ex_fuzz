defmodule ExFuzz.Generators.Float do
  @moduledoc false

  # Floats between bounds.

  @behaviour ExFuzz.Generators.Type

  @type params :: {low :: float(), high :: float()}

  # Takes the first 8 bytes, little-endian, zero-padded. Folds a value outside the bounds into them.
  @impl true
  @spec decode(params(), binary()) :: float()
  def decode({low, high}, bytes) do
    <<bits::little-64>> = binary_part(bytes <> <<0::64>>, 0, 8)
    <<sign::1, exponent::11, fraction::52>> = <<bits::64>>
    <<x::float>> = <<sign::1, min(exponent, 0x7FE)::11, fraction::52>>

    if x >= low and x <= high do
      x
    else
      # A point between the bounds, picked by the fraction.
      at = fraction / 2 ** 52
      (low * (1 - at) + high * at) |> max(low) |> min(high)
    end
  end

  @impl true
  @spec encode(params(), term()) :: {:ok, binary()} | :error
  def encode({low, high}, x) when is_float(x) and x >= low and x <= high,
    do: {:ok, <<x::float-little>>}

  def encode(_bounds, _x), do: :error
end
