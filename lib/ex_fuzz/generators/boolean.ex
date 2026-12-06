defmodule ExFuzz.Generators.Boolean do
  @moduledoc false

  # Booleans.

  @behaviour ExFuzz.Generators.Type

  @type params :: nil

  import Bitwise

  # Takes the lowest bit of the first byte.
  @impl true
  @spec decode(params(), binary()) :: boolean()
  def decode(_params, <<byte, _::binary>>), do: (byte &&& 1) == 1
  def decode(_params, <<>>), do: false

  @impl true
  @spec encode(params(), term()) :: {:ok, binary()} | :error
  def encode(_params, true), do: {:ok, <<1>>}
  def encode(_params, false), do: {:ok, <<0>>}
  def encode(_params, _value), do: :error
end
