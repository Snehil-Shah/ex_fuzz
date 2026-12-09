defmodule ExFuzz.Generators.Constant do
  @moduledoc false

  # A fixed value.

  @behaviour ExFuzz.Generators.Type

  @type params :: term()

  @impl true
  @spec decode(params(), binary()) :: term()
  def decode(value, _bytes), do: value

  @impl true
  @spec encode(params(), term()) :: {:ok, binary()} | :error
  def encode(expected, value), do: if(value === expected, do: {:ok, <<>>}, else: :error)
end
