defmodule ExFuzz.Corpus do
  @moduledoc false

  # Input corpus.

  alias ExFuzz.Config

  @version "ex_fuzz v1"

  @typedoc "A fuzz test input."
  @type input :: binary() | number() | boolean()

  @doc "The test's corpus."
  @spec load(module(), atom()) :: [{Path.t(), [input()]}]
  def load(module, test), do: read(dir(Config.get(:corpus_dir), module, test))

  @doc "Saves `inputs` to the test's corpus. Returns its path."
  @spec save(module(), atom(), [input()]) :: Path.t()
  def save(module, test, inputs), do: write(dir(Config.get(:corpus_dir), module, test), inputs)

  @doc "The test's cache."
  @spec load_cache(module(), atom()) :: [{Path.t(), [input()]}]
  def load_cache(module, test), do: read(dir(Config.get(:cache_dir), module, test))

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
        for file <- Enum.sort(files), path = Path.join(dir, file), do: {path, decode!(path)}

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
  defp literal(input) when is_integer(input) or is_boolean(input), do: to_string(input)

  defp escape(?"), do: ~S(\")
  defp escape(?\\), do: ~S(\\)
  defp escape(?#), do: ~S(\#)
  defp escape(?\n), do: ~S(\n)
  defp escape(?\r), do: ~S(\r)
  defp escape(?\t), do: ~S(\t)
  defp escape(byte) when byte in 0x20..0x7E, do: <<byte>>
  defp escape(byte), do: "\\x" <> Base.encode16(<<byte>>)

  # Line endings may be `\r\n` after a git checkout.
  defp decode!(path) do
    [version | lines] = path |> File.read!() |> String.split("\n")
    literals = for line <- lines, line = String.trim_trailing(line, "\r"), line != "", do: line
    inputs = Enum.map(literals, &decode_literal/1)

    if String.trim_trailing(version, "\r") != @version or inputs == [] or :error in inputs do
      raise "invalid corpus file: #{path}"
    end

    inputs
  end

  defp decode_literal(literal) do
    case Code.string_to_quoted(literal, existing_atoms_only: true) do
      {:ok, input} when is_binary(input) or is_number(input) or is_boolean(input) -> input
      # Negative numbers read as `-` applied to a number.
      {:ok, {:-, _, [number]}} when is_number(number) -> -number
      _ -> :error
    end
  end
end
