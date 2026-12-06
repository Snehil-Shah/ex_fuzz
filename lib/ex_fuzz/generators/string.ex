defmodule ExFuzz.Generators.String do
  @moduledoc false

  # Strings of a kind.

  @behaviour ExFuzz.Generators.Type

  @type kind :: :utf8 | :ascii | :printable | :alphanumeric
  @type params :: {kind(), min :: non_neg_integer(), max :: non_neg_integer() | :infinity}

  @ascii_chars ?\s..?~
  @alphanumeric_chars "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
  @printable_chars ~c"\n\r\t\v\b\f\e\d\a"
  @printable_ranges [0x20..0x7E, 0xA0..0xD7FF, 0xE000..0xFFFD, 0x10000..0x10FFFF]

  # Keeps characters of the kind, and folds any other byte into one.
  @impl true
  @spec decode(params(), binary()) :: String.t()
  def decode({kind, min, max}, bytes) do
    chars = chars(bytes, kind, [])
    count = length(chars)

    chars =
      cond do
        count > max -> Enum.take(chars, max)
        count < min -> chars ++ List.duplicate(fold(kind, 0), min - count)
        true -> chars
      end

    IO.iodata_to_binary(chars)
  end

  @impl true
  @spec encode(params(), term()) :: {:ok, binary()} | :error
  def encode({kind, min, max}, value) do
    if is_binary(value) and String.valid?(value) and
         fits?(String.to_charlist(value), kind, min, max),
       do: {:ok, value},
       else: :error
  end

  defp fits?(chars, kind, min, max),
    do: length(chars) >= min and length(chars) <= max and Enum.all?(chars, &char?(kind, &1))

  # Each character of `bytes`, of the kind.
  defp chars(<<char::utf8, rest::binary>>, kind, acc) do
    if char?(kind, char),
      do: chars(rest, kind, [<<char::utf8>> | acc]),
      else: chars(rest, kind, [fold(kind, char) | acc])
  end

  defp chars(<<byte, rest::binary>>, kind, acc), do: chars(rest, kind, [fold(kind, byte) | acc])
  defp chars(<<>>, _kind, acc), do: Enum.reverse(acc)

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
