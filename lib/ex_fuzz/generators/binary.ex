defmodule ExFuzz.Generators.Binary do
  @moduledoc false

  # Binaries.

  @behaviour ExFuzz.Generators.Type

  @impl true
  def decode(_opts, bytes), do: bytes

  @impl true
  def encode(_opts, value) when is_binary(value), do: {:ok, value}
  def encode(_opts, _value), do: :error
end
