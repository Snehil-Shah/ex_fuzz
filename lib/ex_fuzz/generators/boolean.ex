defmodule ExFuzz.Generators.Boolean do
  @moduledoc false

  # Booleans.

  @behaviour ExFuzz.Generators.Type

  import Bitwise

  # Takes the lowest bit of the first byte.
  @impl true
  def decode(_opts, <<byte, _::binary>>), do: (byte &&& 1) == 1
  def decode(_opts, <<>>), do: false

  @impl true
  def encode(_opts, true), do: {:ok, <<1>>}
  def encode(_opts, false), do: {:ok, <<0>>}
  def encode(_opts, _value), do: :error
end
