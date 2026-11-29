defmodule SampleDep.Checksum do
  @moduledoc false

  # Raises when a 32-bit checksum matches the data after it.

  def check(<<sum::32-little, data::binary>>) when data != "" do
    if sum == :erlang.phash2(data, 2 ** 32), do: raise("checksum")
  end

  def check(_), do: :ok
end
