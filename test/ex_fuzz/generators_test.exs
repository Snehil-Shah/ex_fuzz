defmodule ExFuzz.GeneratorsTest do
  use ExUnit.Case, async: true

  import ExFuzz.Generators

  alias ExFuzz.Generators

  defp decode(generator, bytes), do: Generators.__decode__(generator, bytes)
  defp encode(generator, value), do: Generators.__encode__(generator, value)

  # Byte strings of up to 32 bytes.
  defp byte_strings do
    :rand.seed(:exsss, 1)

    for _ <- 1..1_000 do
      for _ <- 1..(:rand.uniform(33) - 1)//1, into: "", do: <<:rand.uniform(256) - 1>>
    end
  end

  defp generators do
    [
      binary: binary(),
      utf8: string(:utf8),
      ascii: string(:ascii),
      printable: string(:printable),
      alphanumeric: string(:alphanumeric),
      integer: integer(),
      range: integer(-5..5),
      stepped: integer(10..100//10),
      float: float(),
      bounded: float(min: 1.0, max: 2.0),
      boolean: boolean()
    ]
  end

  test "empty bytes give the simplest value" do
    simplest = [
      binary: "",
      utf8: "",
      ascii: "",
      printable: "",
      alphanumeric: "",
      integer: 0,
      range: 0,
      stepped: 10,
      float: 0.0,
      bounded: 1.0,
      boolean: false
    ]

    for {name, generator} <- generators() do
      assert decode(generator, "") === simplest[name], "#{name}"
    end
  end

  test "every byte string decodes to a value the generator accepts" do
    for bytes <- byte_strings(), {name, generator} <- generators() do
      value = decode(generator, bytes)
      assert {:ok, _bytes} = encode(generator, value), "#{name}: #{inspect(bytes)}"
    end
  end

  test "a value decodes back from its encoding" do
    values = [
      binary: <<0, 255, "abc">>,
      utf8: "héllo ✓",
      ascii: "Hello, world!",
      printable: "tab\there é",
      alphanumeric: "abcXYZ019",
      integer: -0x8000_0000_0000_0000,
      integer: 0x7FFF_FFFF_FFFF_FFFF,
      range: -5,
      stepped: 70,
      float: -1.5e-300,
      float: 1.0e308,
      bounded: 1.25,
      boolean: true,
      boolean: false
    ]

    for {name, value} <- values do
      generator = generators()[name]
      assert {:ok, bytes} = encode(generator, value)
      assert decode(generator, bytes) == value, "#{name}"
    end
  end

  test "values are in their bytes as they are" do
    assert decode(string(:ascii), "hello") == "hello"
    assert decode(string(:utf8), "héllo") == "héllo"
    assert decode(integer(), <<31_337::signed-little-64>>) == 31_337
    assert decode(integer(1..100_000), <<31_337::signed-little-64>>) == 31_337
    assert encode(integer(), 31_337) == {:ok, <<31_337::signed-little-64>>}
    assert decode(float(), <<1.5::float-little>>) == 1.5
  end

  test "bytes outside a string's kind fold into it" do
    assert decode(string(:utf8), <<"a", 0xFF, "b">>) == "aÿb"
    assert decode(string(:ascii), <<"a", 0, "b">>) |> String.length() == 3
    assert decode(string(:alphanumeric), "a-b") |> String.length() == 3
    assert decode(string(:printable), <<"a", 1, "b">>) |> String.length() == 3
  end

  test "integers outside a range fold into it" do
    assert decode(integer(1..10), <<31_337::signed-little-64>>) in 1..10
    assert decode(integer(10..100//10), <<31_337::signed-little-64>>) in 10..100//10
  end

  test "floats outside the bounds fold into them" do
    x = decode(float(min: 1, max: 2.0), <<31.5::float-little>>)
    assert is_float(x) and x >= 1.0 and x <= 2.0
  end

  test "NaN and infinity become finite floats" do
    for bits <- [0x7FF0_0000_0000_0000, 0xFFF0_0000_0000_0000, 0x7FF8_0000_0000_0001] do
      assert is_float(decode(float(), <<bits::little-64>>))
    end
  end

  test "an integer reads 8 bytes, zero-padded" do
    assert decode(integer(), <<1>>) == 1
    assert decode(integer(), <<1::signed-little-64, "rest">>) == 1
  end

  test "rejects values the generator can't give" do
    assert encode(binary(), 1) == :error
    assert encode(string(:utf8), <<0xFF>>) == :error
    assert encode(string(:ascii), "é") == :error
    assert encode(string(:alphanumeric), "a-b") == :error
    assert encode(integer(), 2 ** 63) == :error
    assert encode(integer(1..10), 11) == :error
    assert encode(boolean(), 1) == :error
    assert encode(float(), 1) == :error
    assert encode(float(min: 1.0, max: 2.0), 2.5) == :error
  end

  test "strings are UTF-8 by default" do
    assert string() == string(:utf8)
  end

  test "rejects unknown string kinds and unusable ranges" do
    assert_raise ArgumentError, fn -> string(:latin1) end
    assert_raise ArgumentError, fn -> integer(1..0//1) end
    assert_raise ArgumentError, fn -> integer(0..(2 ** 64)) end
    assert_raise ArgumentError, fn -> float(min: 2.0, max: 1.0) end
    assert_raise ArgumentError, fn -> float(max: 2 ** 1024) end
    assert_raise ArgumentError, fn -> float(min: :zero) end
  end
end
