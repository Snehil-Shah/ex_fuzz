# Getting started

This guide walks you through some of the good practices for setting up fuzz testing in your Elixir projects.

## Writing a good target

Fuzzing pays off most on code that handles input it doesn't control: parsers, decoders, encoders, formatters, protocol handlers, and anything that reads files, network data or user input.

```elixir
defmodule MyApp.ParserTest do
  use ExUnit.Case
  use ExFuzz

  @tag timeout: 100
  fuzz "parse/1 never crashes", source <- string(), seeds: ["a = 1", "[1, 2]", "# note"] do
    case MyApp.Parser.parse(source) do
      {:ok, _ast} -> :ok
      {:error, _reason} -> :ok
    end
  end
end
```

* **Cover the function's domain**: Pick [generators](ExFuzz.Generators.html) for the whole input space the function allows, not just the inputs you expect. The edge cases you leave out are the ones fuzzing is there to find.
* **Choose small and diverse seeds**: A few short seeds that each show one feature reach more code, sooner, than one big seed that has them all (see [Corpus](corpus.md#seeds)).

## Fuzzing in CI

Fuzzing is meant to run in longer sessions, usually on a nightly or weekly schedule. See [`fuzz.yml`](https://github.com/Snehil-Shah/ex_fuzz/blob/main/examples/fuzz.yml) for an example GitHub Actions workflow that runs fuzzing sessions per target twice a week (or on demand), keeping each test's corpus between sessions and opening a pull request for each new failing fixture.

You can also run shorter (~5 minutes) fuzzing sessions on pull requests to catch bugs in new code early.

## When it fails

Failing inputs are saved to [`:corpus_dir`](configuration.md#options), by `mix fuzz` locally or by the workflow's pull request (see [Corpus](corpus.md#saved-inputs)). Once they're in your tree, `mix test` replays them and fails until the bug is fixed.

Push the fix to the pull request's branch and merge them together. The inputs stay as a regression test, so the bug can't come back unnoticed.
