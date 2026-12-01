defmodule SampleDep.Keys do
  @moduledoc false

  # Map lookups and patterns, logged against the map's keys.

  def get(map), do: Map.get(map, "type")
  def access(map), do: map["kind"]
  def path(map), do: get_in(map, ["outer", "inner"])
  def has_key(map), do: Map.has_key?(map, "type")
  def fetch(map), do: Map.fetch(map, "type")

  def head(%{"type" => type}), do: type
  def head(other), do: other

  def nested_value(%{"data" => %{"type" => type}}), do: type
  def nested_value(other), do: other

  def nested(input) do
    case input do
      {:ok, %{"data" => data}} -> data
      _ -> :error
    end
  end

  # A key only known at runtime, against the map's keys.
  def runtime(map, key), do: Map.get(map, key)

  # A single byte: nothing to log.
  def single_byte(map), do: Map.get(map, "x")
end
