defmodule SampleDep.IntegerCase do
  @moduledoc false

  # Raises when a `case` matches the input's leading 32-bit little-endian integer.

  def check(<<n::32-little, _::binary>>) do
    case n do
      0xCAFEBABE -> raise "integer case"
      _ -> :ok
    end
  end

  def check(_), do: :ok
end
