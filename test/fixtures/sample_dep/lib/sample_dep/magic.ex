defmodule SampleDep.Magic do
  @moduledoc false

  # Raises only on inputs starting with "MAGIC".

  def check(<<"MAGIC", _::binary>>), do: raise("magic")
  def check(_), do: :ok
end
