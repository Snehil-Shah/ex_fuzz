defmodule SampleDep.Literals do
  @moduledoc false

  # Literals that clause coverage can't guide a fuzzer to.

  def check(<<"MAGIC", _::binary>>), do: :magic
  def check(<<?B, ?X, _::binary>>), do: :short
  def check(<<0xCAFEBABE::32, _::binary>>), do: :integer
  def check(<<0xDEADBEEF::32-little, _, "END">>), do: :little
  def check("GET " <> _), do: :prefix
  def check(input) when input == "exact", do: :guard
  def check("a literal longer than thirty-two bytes" <> _), do: :long
  def check(input), do: nested(input)

  defp nested(input) do
    case input do
      "CASE" <> _ -> :case
      "MAGIC" <> _ -> :again
      _ -> "a body string"
    end
  end

  def compare(input, n) when n == 0x12345678, do: input

  def compare(input, n) do
    cond do
      input == "BODY" -> :body
      String.starts_with?(input, "PREFIX") -> :call
      70_000 < n -> :integer
      n == 0.75 -> :float
      true -> "a body string"
    end
  end

  def lookup(map), do: {Map.get(map, "type", "fallback"), map["kind"], get_in(map, ["outer"])}

  def match(0xFEEDFACE), do: :integer
  def match(-70_000), do: :negative
  def match([1, 2.25 | _]), do: :float
  def match(_), do: :other
end
