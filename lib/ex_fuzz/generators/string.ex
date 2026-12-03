defmodule ExFuzz.Generators.String do
  @moduledoc false

  # Strings of a kind.

  @behaviour ExFuzz.Generators.Type

  @ascii_chars ?\s..?~
  @alphanumeric_chars "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
  @printable_chars ~c"\n\r\t\v\b\f\e\d\a"
  @printable_ranges [0x20..0x7E, 0xA0..0xD7FF, 0xE000..0xFFFD, 0x10000..0x10FFFF]

  # Keeps characters of the kind, and folds any other byte into one.
  @impl true
  def decode(kind, bytes), do: decode(bytes, kind, [])

  @impl true
  def encode(kind, value) do
    if is_binary(value) and String.valid?(value) and
         Enum.all?(String.to_charlist(value), &char?(kind, &1)),
       do: {:ok, value},
       else: :error
  end

  defp decode(<<char::utf8, rest::binary>>, kind, acc) do
    if char?(kind, char),
      do: decode(rest, kind, [<<char::utf8>> | acc]),
      else: decode(rest, kind, [fold(kind, char) | acc])
  end

  defp decode(<<byte, rest::binary>>, kind, acc), do: decode(rest, kind, [fold(kind, byte) | acc])
  defp decode(<<>>, _kind, acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp char?(:utf8, _char), do: true
  defp char?(:ascii, char), do: char in @ascii_chars
  defp char?(:alphanumeric, char), do: char in ?a..?z or char in ?A..?Z or char in ?0..?9

  defp char?(:printable, char),
    do: char in @printable_chars or Enum.any?(@printable_ranges, &(char in &1))

  # A character of the kind, picked by `n`.
  defp fold(:utf8, byte), do: <<byte::utf8>>
  defp fold(:alphanumeric, n), do: <<:binary.at(@alphanumeric_chars, rem(n, 62))>>
  defp fold(_ascii_or_printable, n), do: <<?\s + rem(n, 95)>>
end
