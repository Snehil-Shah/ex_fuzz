defmodule SampleDep.EqualGuard do
  @moduledoc false

  # Raises when a guard finds the input's two comma-separated parts equal, 8 bytes or longer.

  def check(input), do: parts(String.split(input, ",", parts: 2))

  defp parts([left, right]) when left == right and byte_size(left) >= 8, do: raise("equal guard")
  defp parts([_left, _right]), do: :unequal
  defp parts(_parts), do: :ok
end
