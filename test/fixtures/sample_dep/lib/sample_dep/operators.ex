defmodule SampleDep.Operators do
  @moduledoc false

  # Comparisons in bodies.

  def equal(a, b), do: a == b
  def strict(a, b), do: a === b
  def different(a, b), do: a != b
  def ordered(a, b), do: {a < b, a >= b}
  def literal(a), do: a == "literal"
  def filter(list), do: for(x <- list, x > 1, do: x)

  # Sends `left`, then `right`.
  def in_order(pid, left, right), do: send(pid, left) == send(pid, right)

  # Two constants: nothing to log.
  def constants, do: :a == :b
end
