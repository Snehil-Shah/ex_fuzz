defmodule SampleDep.Typed do
  @moduledoc false

  # Raises on one string, integer and float, matched in turn.

  def check(string, n, x) do
    case string do
      "open sesame" -> integer(n, x)
      _ -> :ok
    end
  end

  defp integer(31_337, x), do: float(x)
  defp integer(_n, _x), do: :ok

  defp float(2.5), do: raise("typed")
  defp float(_x), do: :ok
end
