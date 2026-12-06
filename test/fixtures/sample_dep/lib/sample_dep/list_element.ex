defmodule SampleDep.ListElement do
  @moduledoc false

  # Raises when the list's third element is a magic number.

  def check([_, _, 0xC0FFEE | _]), do: raise("list element")
  def check(_list), do: :ok
end
