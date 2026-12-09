defmodule ExFuzz.GeneratorsTest do
  use ExUnit.Case, async: true

  import ExFuzz.Generators

  alias ExFuzz.Generators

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
      sized: binary(min_length: 2, max_length: 4),
      utf8: string(:utf8),
      short: string(:alphanumeric, max_length: 3),
      exact: string(:ascii, length: 2),
      ascii: string(:ascii),
      printable: string(:printable),
      alphanumeric: string(:alphanumeric),
      integer: integer(),
      range: integer(-5..5),
      stepped: integer(10..100//10),
      float: float(),
      bounded: float(min: 1.0, max: 2.0),
      boolean: boolean(),
      member: member_of([:a, "b", {1, 2}])
    ]
  end

  test "empty bytes give the simplest value" do
    simplest = [
      binary: "",
      sized: <<0, 0>>,
      utf8: "",
      short: "",
      exact: "  ",
      ascii: "",
      printable: "",
      alphanumeric: "",
      integer: 0,
      range: 0,
      stepped: 10,
      float: 0.0,
      bounded: 1.0,
      boolean: false,
      member: :a
    ]

    for {name, generator} <- generators() do
      assert Generators.__decode__(generator, [""]) === simplest[name], "#{name}"
    end
  end

  test "every byte string decodes to a value the generator accepts" do
    for bytes <- byte_strings(), {name, generator} <- generators() do
      value = Generators.__decode__(generator, [bytes])
      assert {:ok, _parts} = Generators.__encode__(generator, value), "#{name}: #{inspect(bytes)}"
    end
  end

  test "a value decodes back from its encoding" do
    values = [
      binary: <<0, 255, "abc">>,
      sized: "abc",
      utf8: "héllo ✓",
      short: "aZ9",
      exact: "hi",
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
      boolean: false,
      member: {1, 2}
    ]

    for {name, value} <- values do
      generator = generators()[name]
      assert {:ok, parts} = Generators.__encode__(generator, value)
      assert Generators.__decode__(generator, parts) == value, "#{name}"
    end
  end

  test "values are in their bytes as they are" do
    assert Generators.__decode__(string(:ascii), ["hello"]) == "hello"
    assert Generators.__decode__(string(:utf8), ["héllo"]) == "héllo"
    assert Generators.__decode__(integer(), [<<31_337::signed-little-64>>]) == 31_337
    assert Generators.__decode__(integer(1..100_000), [<<31_337::signed-little-64>>]) == 31_337
    assert Generators.__encode__(integer(), 31_337) == {:ok, [<<31_337::signed-little-64>>]}
    assert Generators.__decode__(float(), [<<1.5::float-little>>]) == 1.5
  end

  test "bytes outside a string's kind fold into it" do
    assert Generators.__decode__(string(:utf8), [<<"a", 0xFF, "b">>]) == "aÿb"
    assert Generators.__decode__(string(:ascii), [<<"a", 0, "b">>]) |> String.length() == 3
    assert Generators.__decode__(string(:alphanumeric), ["a-b"]) |> String.length() == 3
    assert Generators.__decode__(string(:printable), [<<"a", 1, "b">>]) |> String.length() == 3
  end

  test "binaries and strings are cut or padded to their length" do
    assert Generators.__decode__(binary(max_length: 2), ["abcd"]) == "ab"
    assert Generators.__decode__(binary(min_length: 3), ["a"]) == <<?a, 0, 0>>
    assert Generators.__decode__(binary(length: 2), ["abcd"]) == "ab"
    # Lengths count codepoints, not bytes.
    assert Generators.__decode__(string(:utf8, max_length: 2), ["héllo"]) == "hé"
    assert Generators.__decode__(string(:alphanumeric, min_length: 3), ["x"]) == "xaa"
  end

  test "integers outside a range fold into it" do
    assert Generators.__decode__(integer(1..10), [<<31_337::signed-little-64>>]) in 1..10

    assert Generators.__decode__(integer(10..100//10), [<<31_337::signed-little-64>>]) in 10..100//10
  end

  test "floats outside the bounds fold into them" do
    x = Generators.__decode__(float(min: 1, max: 2.0), [<<31.5::float-little>>])
    assert is_float(x) and x >= 1.0 and x <= 2.0
  end

  test "NaN and infinity become finite floats" do
    for bits <- [0x7FF0_0000_0000_0000, 0xFFF0_0000_0000_0000, 0x7FF8_0000_0000_0001] do
      assert is_float(Generators.__decode__(float(), [<<bits::little-64>>]))
    end
  end

  test "an integer reads 8 bytes, zero-padded" do
    assert Generators.__decode__(integer(), [<<1>>]) == 1
    assert Generators.__decode__(integer(), [<<1::signed-little-64, "rest">>]) == 1
  end

  test "rejects values the generator can't give" do
    assert Generators.__encode__(binary(), 1) == :error
    assert Generators.__encode__(binary(max_length: 2), "abc") == :error
    assert Generators.__encode__(string(:utf8, length: 2), "é") == :error
    assert Generators.__encode__(string(:utf8), <<0xFF>>) == :error
    assert Generators.__encode__(string(:ascii), "é") == :error
    assert Generators.__encode__(string(:alphanumeric), "a-b") == :error
    assert Generators.__encode__(integer(), 2 ** 63) == :error
    assert Generators.__encode__(integer(1..10), 11) == :error
    assert Generators.__encode__(boolean(), 1) == :error
    assert Generators.__encode__(float(), 1) == :error
    assert Generators.__encode__(float(min: 1.0, max: 2.0), 2.5) == :error
  end

  test "a member is picked by index, folded into the indexes like an integer" do
    member = member_of([:a, :b, :c])
    assert Generators.__decode__(member, [<<2>>]) == :c
    assert Generators.__decode__(member, [<<31_337::signed-little-64>>]) in [:a, :b, :c]
    assert Generators.__encode__(member, :b) == {:ok, [<<1::signed-little-64>>]}
    assert Generators.__encode__(member, :z) == :error
  end

  test "a constant takes a part it ignores" do
    assert Generators.__parts__(constant(:a)) == 1
    assert Generators.__decode__(constant(:a), [""]) == :a
    assert Generators.__decode__(constant(:a), [<<1, 2, 3>>]) == :a
    assert Generators.__encode__(constant(:a), :a) == {:ok, [""]}
    assert Generators.__encode__(constant(:a), :b) == :error
  end

  test "positive and non-negative integers, and bytes, are integers in their ranges" do
    max = 0x7FFF_FFFF_FFFF_FFFF

    for {generator, min, max} <- [
          {positive_integer(), 1, max},
          {non_negative_integer(), 0, max},
          {byte(), 0, 255}
        ] do
      assert Generators.__parts__(generator) == 1
      assert Generators.__decode__(generator, [<<0>>]) in min..max

      assert Generators.__decode__(generator, [<<255, 255, 255, 255, 255, 255, 255, 255>>]) in min..max

      assert {:ok, _} = Generators.__encode__(generator, min)
      assert {:ok, _} = Generators.__encode__(generator, max)
      assert Generators.__encode__(generator, min - 1) == :error
    end
  end

  test "nullable gives the generator's values or nil" do
    maybe = nullable(integer())
    assert Generators.__parts__(maybe) == 3
    assert Generators.__decode__(maybe, ["", "", ""]) == 0
    assert Generators.__decode__(maybe, [<<1>>, <<7>>, ""]) == nil

    assert Generators.__encode__(maybe, nil) ==
             {:ok, [<<1::signed-little-64>>, <<0::signed-little-64>>, ""]}

    assert Generators.__encode__(maybe, 7) ==
             {:ok, [<<0::signed-little-64>>, <<7::signed-little-64>>, ""]}
  end

  test "a tuple or fixed map takes a byte part per element, in order" do
    pair = tuple({integer(), string()})
    assert Generators.__parts__(pair) == 2
    assert Generators.__parts__(tuple({pair, boolean()})) == 3
    assert Generators.__decode__(pair, [<<5>>, "hi"]) == {5, "hi"}
    assert Generators.__encode__(pair, {5, "hi"}) == {:ok, [<<5::signed-little-64>>, "hi"]}

    # In key order: `:a`, then `:b`.
    map = fixed_map(b: boolean(), a: integer())
    assert Generators.__decode__(map, [<<7>>, <<1>>]) == %{a: 7, b: true}
    assert Generators.__encode__(map, %{a: 7, b: true}) == {:ok, [<<7::signed-little-64>>, <<1>>]}

    assert Generators.__encode__(pair, {5}) == :error
    assert Generators.__encode__(map, %{a: 7}) == :error
  end

  test "an optional map takes a presence part before each optional key's parts" do
    map = optional_map(%{a: integer(), b: boolean()})
    assert Generators.__parts__(map) == 4
    assert Generators.__decode__(map, [<<1>>, <<7>>, <<0>>, <<1>>]) == %{a: 7}
    # A missing key gets its value's default parts.
    assert Generators.__encode__(map, %{a: 7}) ==
             {:ok, [<<1>>, <<7::signed-little-64>>, <<0>>, <<0>>]}

    required = optional_map(%{a: integer(), b: boolean()}, [:b])
    assert Generators.__parts__(required) == 3
    assert Generators.__encode__(required, %{b: true}) == :error
    assert Generators.__encode__(required, %{a: 1, c: 2}) == :error
  end

  test "a map of keys and values takes a count part, then a slot per entry" do
    map = map_of(string(), boolean(), max_length: 2)
    assert Generators.__parts__(map) == 5
    # Keys that come out the same are kept once.
    assert Generators.__decode__(map, [<<2>>, "a", <<1>>, "a", <<0>>]) == %{"a" => false}

    assert Generators.__encode__(map, %{"b" => true, "a" => false}) ==
             {:ok, [<<2::signed-little-64>>, "a", <<0>>, "b", <<1>>]}

    assert Generators.__encode__(map, %{"a" => true, "b" => true, "c" => true}) == :error
  end

  test "one_of takes a selector part, then every alternative's parts" do
    generator = one_of([integer(), tuple({boolean(), string()})])
    assert Generators.__parts__(generator) == 4
    assert Generators.__decode__(generator, [<<0>>, <<7>>, <<1>>, "x"]) == 7
    assert Generators.__decode__(generator, [<<1>>, <<7>>, <<1>>, "x"]) == {true, "x"}

    # The other alternatives get their default parts.
    assert Generators.__encode__(generator, {true, "x"}) ==
             {:ok, [<<1::signed-little-64>>, <<0::64>>, <<1>>, "x"]}

    assert Generators.__encode__(generator, :none) == :error
  end

  test "a list of elements takes a count part, then a slot of parts per element" do
    list = list_of(string(), max_length: 3)
    assert Generators.__parts__(list) == 4
    assert Generators.__decode__(list, [<<2>>, "a", "b", "c"]) == ["a", "b"]
    # The unused slots get the default parts.
    assert Generators.__encode__(list, ["x"]) == {:ok, [<<1::signed-little-64>>, "x", "", ""]}
    assert Generators.__encode__(list, ["a", "b", "c", "d"]) == :error

    # The count folds into the lengths.
    bounded = list_of(string(), min_length: 2, max_length: 3)
    assert Generators.__decode__(bounded, ["", "a", "b", "c"]) == ["a", "b"]

    assert Generators.__encode__(list_of(integer(), max_length: 2), [1, :two]) == :error

    pairs = list_of(tuple({string(), boolean()}), length: 2)
    assert Generators.__parts__(pairs) == 5

    assert Generators.__decode__(pairs, ["", "a", <<1>>, "b", <<0>>]) == [
             {"a", true},
             {"b", false}
           ]
  end

  test "a fixed list takes a byte part per element" do
    list = fixed_list([integer(), string()])
    assert Generators.__parts__(list) == 2
    assert Generators.__decode__(list, [<<5>>, "hi"]) == [5, "hi"]
    assert Generators.__encode__(list, [5, "hi"]) == {:ok, [<<5::signed-little-64>>, "hi"]}
    assert Generators.__encode__(list, [5]) == :error
    assert Generators.__encode__(list, {5, "hi"}) == :error
  end

  test "composite values decode from any parts, and back" do
    generator =
      tuple({
        fixed_map(%{"k" => string(:ascii)}),
        member_of([:x, :y]),
        one_of([boolean(), string()]),
        list_of(float(), max_length: 2),
        list_of(string(:ascii), max_length: 2),
        optional_map(%{a: integer(), b: string()}, [:b]),
        map_of(string(:alphanumeric), boolean(), max_length: 2),
        fixed_list([constant(:c), nullable(byte())])
      })

    for bytes <- byte_strings() do
      variants = [bytes, String.reverse(bytes), bytes <> "x", "x" <> bytes, bytes <> bytes]
      parts = for i <- 1..Generators.__parts__(generator), do: Enum.at(variants, rem(i, 5))
      value = Generators.__decode__(generator, parts)
      assert {:ok, parts} = Generators.__encode__(generator, value)
      assert length(parts) == Generators.__parts__(generator)
      assert Generators.__decode__(generator, parts) == value
    end
  end

  test "strings are UTF-8 by default" do
    assert string() == string(:utf8)
  end

  test "rejects unknown string kinds, and unusable ranges, bounds and lengths" do
    assert_raise ArgumentError, fn -> string(:latin1) end
    assert_raise ArgumentError, fn -> binary(min_length: 3, max_length: 2) end
    assert_raise ArgumentError, fn -> string(:utf8, length: -1) end
    assert_raise ArgumentError, fn -> integer(1..0//1) end
    assert_raise ArgumentError, fn -> integer(0..(2 ** 64)) end
    assert_raise ArgumentError, fn -> float(min: 2.0, max: 1.0) end
    assert_raise ArgumentError, fn -> float(max: 2 ** 1024) end
    assert_raise ArgumentError, fn -> float(min: :zero) end
  end

  test "rejects composites of anything but generators, and members that aren't literals" do
    assert_raise ArgumentError, fn -> tuple({integer(), 1}) end
    assert_raise ArgumentError, fn -> fixed_map(%{a: 1}) end
    assert_raise ArgumentError, fn -> fixed_map(%{self() => integer()}) end
    assert_raise ArgumentError, fn -> member_of([]) end
    assert_raise ArgumentError, fn -> member_of([self()]) end
    assert_raise ArgumentError, fn -> constant([self()]) end
    assert_raise ArgumentError, fn -> fixed_list([integer(), 1]) end
    assert_raise ArgumentError, fn -> nullable(1) end
    assert_raise ArgumentError, fn -> optional_map(%{a: integer()}, [:b]) end
    assert_raise ArgumentError, fn -> map_of(string(), integer()) end

    assert_raise ArgumentError, fn ->
      map_of(string(), integer(), min_length: 1, max_length: 2)
    end

    assert_raise ArgumentError, fn -> one_of([]) end
    assert_raise ArgumentError, fn -> one_of([integer(), 1]) end
  end

  test "lists need a maximum length" do
    assert_raise ArgumentError, fn -> list_of(integer()) end
    assert_raise ArgumentError, fn -> list_of(string(), min_length: 1) end
  end
end
