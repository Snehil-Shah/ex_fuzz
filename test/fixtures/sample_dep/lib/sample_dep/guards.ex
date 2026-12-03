defmodule SampleDep.Guards do
  @moduledoc false

  # Guards, logged in each clause against what they compare a bound variable with.

  def equal(x) when x == "exact", do: :exact
  def equal(x), do: x

  def integer(n) when n > 70_000, do: :big
  def integer(n), do: n

  def float(x) when x == 2.5, do: :float
  def float(x), do: x

  def segment(<<head::binary-size(5), _::binary>>) when head == "MAGIC", do: :magic
  def segment(<<n::32-little, _::binary>>) when n == 0xCAFEBABE, do: :little
  def segment(other), do: other

  def nested({:ok, %{"type" => type}}) when type in ["one", "two"], do: type
  def nested(other), do: other

  def map_key(map) when is_map_key(map, "type"), do: :type
  def map_key(_map), do: :none

  def same(x, y) when x == y, do: :same
  def same(x, _y), do: x

  def pair({a, b}) when a == b, do: :pair
  def pair(other), do: other

  # A guard on a computed value: nothing to log.
  def computed(x) when byte_size(x) > 3, do: :long
  def computed(_x), do: :short
end
