defmodule SampleDep.Repeated do
  @moduledoc false

  # Raises when a repeated variable matches the input's two comma-separated parts, 8 bytes or longer.

  def check(input), do: parts(String.split(input, ",", parts: 2))

  defp parts([part, part]) when byte_size(part) >= 8, do: raise("repeated")
  defp parts([_left, _right]), do: :unequal
  defp parts(_parts), do: :ok
end
