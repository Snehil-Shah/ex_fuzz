defmodule ExFuzz.Generators.Type do
  @moduledoc false

  # Generator behavior.

  @doc "Decodes the value from generated `bytes`."
  @callback decode(opts :: term(), bytes :: binary()) :: term()

  @doc "Encodes `value` to bytes for the generator."
  @callback encode(opts :: term(), value :: term()) :: {:ok, binary()} | :error
end
