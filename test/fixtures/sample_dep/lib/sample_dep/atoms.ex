defmodule SampleDep.Atoms do
  @moduledoc false

  # Turns input into atoms until the VM's atom table is full.

  def leak(input) do
    for i <- 1..1_100_000, do: String.to_atom(input <> Integer.to_string(i))
  end
end
