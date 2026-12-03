defmodule SampleDep.Patterns do
  @moduledoc false

  # Patterns, logged in each clause against what the other clauses compare with.

  def prefix(<<"GET ", _::binary>>), do: :get
  def prefix(<<"POST", _::binary>>), do: :post
  def prefix(other), do: other

  def offset(<<_header::binary-size(4), "TAG", _::binary>>), do: :tagged
  def offset(_), do: :untagged

  def after_byte(<<n, "OK", _::binary>>), do: n
  def after_byte(_), do: :no

  # The literal's offset depends on the input: nothing to log.
  def unknown_offset(<<len, _::binary-size(len), "END">>), do: len
  def unknown_offset(_), do: :no

  # A single byte already gets its own clause: nothing to log.
  def single_byte(<<?a, _::binary>>), do: :a
  def single_byte(_), do: :no

  def in_case(input) do
    case input do
      "CASE" <> _ -> :case
      _ -> :other
    end
  end

  def nested({:ok, [<<"TAG", _::binary>> | _]}), do: :tagged
  def nested(%{"type" => "exact"}), do: :exact
  def nested(other), do: other

  def integer(0xCAFEBABE), do: :magic
  def integer(n), do: n

  def float(1.5), do: :float
  def float(x), do: x

  def in_fn(list), do: Enum.map(list, fn "FN" <> _ -> :fn; other -> other end)

  def in_match(input) do
    <<"MATCH", rest::binary>> = input
    rest
  end

  def twice({x, x}), do: x
  def twice(other), do: other

  def both(x, x), do: :same
  def both(_x, _y), do: :different

  def match_twice(input) do
    {x, x} = input
    x
  end
end
