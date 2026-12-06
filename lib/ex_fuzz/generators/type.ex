defmodule ExFuzz.Generators.Type do
  @moduledoc false

  # Generator behavior.

  @doc "Decodes the value from generated `bytes`."
  @callback decode(params :: term(), bytes :: binary()) :: term()

  @doc "Encodes `value` to bytes for the generator."
  @callback encode(params :: term(), value :: term()) :: {:ok, binary()} | :error
end
