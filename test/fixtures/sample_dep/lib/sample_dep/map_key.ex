defmodule SampleDep.MapKey do
  @moduledoc false

  # Raises when the input's `key=value&...` fields have the key "type".

  def check(input) do
    case input |> String.split("&") |> Map.new(&field/1) do
      %{"type" => _} -> raise "map key"
      _ -> :ok
    end
  end

  defp field(field) do
    case String.split(field, "=", parts: 2) do
      [key, value] -> {key, value}
      [key] -> {key, ""}
    end
  end
end
