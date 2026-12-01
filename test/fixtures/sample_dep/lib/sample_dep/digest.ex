defmodule SampleDep.Digest do
  @moduledoc false

  # Raises when an MD5 digest matches the data after it.

  def check(<<digest::binary-size(16), data::binary>>) do
    if :crypto.hash_equals(digest, :crypto.hash(:md5, data)), do: raise("digest")
  end

  def check(_), do: :ok
end
