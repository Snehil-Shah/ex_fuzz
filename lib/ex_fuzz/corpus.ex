defmodule ExFuzz.Corpus do
  @moduledoc false

  # Input corpus.

  alias ExFuzz.Config

  @version "ex_fuzz v1"

  @typedoc "A fuzz test input."
  @type input :: term()

  @doc "The test's corpus."
  @spec load(module(), atom()) :: [{Path.t(), [input()]}]
  def load(module, test) do
    for {path, decoded} <- read(dir(Config.get(:corpus_dir), module, test)) do
      case decoded do
        {:ok, inputs} -> {path, inputs}
        :error -> raise "invalid corpus file: #{path}"
      end
    end
  end

  @doc "Saves `inputs` to the test's corpus. Returns its path."
  @spec save(module(), atom(), [input()]) :: Path.t()
  def save(module, test, inputs), do: write(dir(Config.get(:corpus_dir), module, test), inputs)

  @doc "The test's cache."
  @spec load_cache(module(), atom()) :: [{Path.t(), [input()]}]
  def load_cache(module, test) do
    # NOTE: Ignore broken corpus files here, as cache is a build artifact, not user managed.
    for {path, {:ok, inputs}} <- read(dir(Config.get(:cache_dir), module, test)),
        do: {path, inputs}
  end

  @doc "Saves `inputs` to the test's cache. Returns its path."
  @spec save_cache(module(), atom(), [input()]) :: Path.t()
  def save_cache(module, test, inputs),
    do: write(dir(Config.get(:cache_dir), module, test), inputs)

  # Normalized corpus directory: `<base>/MyApp.JasonTest/Jason_never_crashes`.
  defp dir(base, module, test), do: Path.join([base, inspect(module), name(test)])

  # `:"fuzz Jason never crashes"` - `Jason_never_crashes`.
  defp name(test) do
    test
    |> Atom.to_string()
    |> String.replace_prefix("fuzz ", "")
    |> String.replace(~r/[^A-Za-z0-9]+/, "_")
    |> String.trim("_")
  end

  defp read(dir) do
    case File.ls(dir) do
      {:ok, files} ->
        for file <- Enum.sort(files), path = Path.join(dir, file), do: {path, decode(path)}

      {:error, :enoent} ->
        []
    end
  end

  defp write(dir, inputs) do
    contents = encode(inputs)
    hash = :crypto.hash(:sha256, contents) |> Base.encode16(case: :lower) |> binary_part(0, 16)
    path = Path.join(dir, hash)
    File.mkdir_p!(dir)
    File.write!(path, contents)
    path
  end

  # Encode inputs as a literal per line.
  defp encode(inputs) do
    @version <> "\n" <> Enum.map_join(inputs, &(literal(&1) <> "\n"))
  end

  # NOTE: `inspect` loses bytes on older Elixir versions, so we hand roll our own deterministic encoder.
  # Ref: https://github.com/elixir-lang/elixir/commit/44085d43476e3db956b03dfe36de65a7da1926a9
  defp literal(input) when is_binary(input),
    do: "\"" <> for(<<byte <- input>>, into: "", do: escape(byte)) <> "\""

  defp literal(input) when is_float(input), do: Float.to_string(input)
  defp literal(input) when is_integer(input), do: Integer.to_string(input)
  defp literal(input) when input in [true, false, nil], do: inspect(input)

  defp literal(input) when is_atom(input) do
    case inspect(input) do
      ":" <> _ = atom -> atom
      _module -> ":" <> inspect(Atom.to_string(input))
    end
  end

  defp literal(input) when is_list(input),
    do: "[" <> Enum.map_join(input, ", ", &literal/1) <> "]"

  defp literal(input) when is_tuple(input),
    do: "{" <> Enum.map_join(Tuple.to_list(input), ", ", &literal/1) <> "}"

  defp literal(input) when is_map(input) do
    pairs = input |> Map.to_list() |> Enum.sort()

    "%{" <>
      Enum.map_join(pairs, ", ", fn {key, value} -> literal(key) <> " => " <> literal(value) end) <>
      "}"
  end

  defp escape(?"), do: ~S(\")
  defp escape(?\\), do: ~S(\\)
  defp escape(?#), do: ~S(\#)
  defp escape(?\n), do: ~S(\n)
  defp escape(?\r), do: ~S(\r)
  defp escape(?\t), do: ~S(\t)
  defp escape(byte) when byte in 0x20..0x7E, do: <<byte>>
  defp escape(byte), do: "\\x" <> Base.encode16(<<byte>>)

  # Line endings may be `\r\n` after a git checkout.
  defp decode(path) do
    [version | lines] = path |> File.read!() |> String.split("\n")
    literals = for line <- lines, line = String.trim_trailing(line, "\r"), line != "", do: line
    inputs = Enum.map(literals, &decode_literal/1)

    if String.trim_trailing(version, "\r") != @version or inputs == [] or :error in inputs,
      do: :error,
      else: {:ok, for({:ok, input} <- inputs, do: input)}
  end

  defp decode_literal(literal) do
    case Code.string_to_quoted(literal, existing_atoms_only: true) do
      {:ok, quoted} -> value(quoted)
      {:error, _reason} -> :error
    end
  end

  defp value(quoted) when is_binary(quoted) or is_number(quoted) or is_atom(quoted),
    do: {:ok, quoted}

  # Negative numbers read as `-` applied to a number.
  defp value({:-, _, [number]}) when is_number(number), do: {:ok, -number}
  defp value(quoted) when is_list(quoted), do: values(quoted)

  defp value({left, right}),
    do: with({:ok, [left, right]} <- values([left, right]), do: {:ok, {left, right}})

  defp value({:{}, _, elements}),
    do: with({:ok, elements} <- values(elements), do: {:ok, List.to_tuple(elements)})

  defp value({:%{}, _, pairs}), do: with({:ok, pairs} <- values(pairs), do: {:ok, Map.new(pairs)})
  defp value(_quoted), do: :error

  defp values(quoted) do
    Enum.reduce_while(quoted, {:ok, []}, fn quoted, {:ok, acc} ->
      case value(quoted) do
        {:ok, value} -> {:cont, {:ok, acc ++ [value]}}
        :error -> {:halt, :error}
      end
    end)
  end
end
