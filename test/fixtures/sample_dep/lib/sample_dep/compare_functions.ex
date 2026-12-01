defmodule SampleDep.CompareFunctions do
  @moduledoc false

  # Calls to compare functions.

  def prefix(input), do: String.starts_with?(input, "PREFIX")
  def prefixes(input), do: String.starts_with?(input, ["GET ", "POST"])
  def suffix(input), do: String.ends_with?(input, ".json")
  def contains(input), do: String.contains?(input, "needle")
  def match(input), do: :binary.match(input, "find")
  def literal_first(input), do: String.contains?("haystack", input)
  def table(input), do: Map.get(%{"alpha" => 1, "omega" => 2}, input)

  def replace(input), do: String.replace(input, "\r\n", "\n")
  def trim(input), do: String.trim_trailing(input, ".json")
  def contains_op(input), do: input =~ "needle"

  # Compare functions, with nothing literal.
  def runtime(input, prefix), do: String.starts_with?(input, prefix)
  def member(input, list), do: input in list

  # A single byte, or a call that isn't a compare function: nothing to log.
  def single_byte(input), do: String.contains?(input, ",")
  def not_compare(dir), do: Path.join(dir, "index.html")
end
