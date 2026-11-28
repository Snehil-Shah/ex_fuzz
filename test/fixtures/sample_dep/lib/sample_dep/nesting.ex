defmodule SampleDep.Nesting do
  @moduledoc false

  # Raises past a nesting depth, as a recursive parser without a depth limit would.

  def check(input), do: depth(input, 0)

  defp depth(<<?[, _::binary>>, 16), do: raise("too deep")
  defp depth(<<?[, rest::binary>>, level), do: depth(rest, level + 1)
  defp depth(_, _), do: :ok
end
