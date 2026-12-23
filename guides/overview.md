# Overview

> Coverage-guided fuzz testing for Elixir.

The quickest and easiest way to start fuzzing your Elixir projects!

```elixir
defmodule JasonTest do
  use ExUnit.Case
  use ExFuzz

  @tag timeout: 100
  fuzz "Jason never crashes", data <- binary(), seeds: ["{}", "[1]"] do
    with {:ok, term} <- Jason.decode(data) do
      assert Jason.decode!(Jason.encode!(term)) == term
    end
  end
end
```

ExFuzz is well-integrated with ExUnit, so your fuzz tests can run alongside your regular tests and use the seed corpus as an ever-growing regression suite.

ExFuzz uses a state-of-the-art [LibAFL](https://github.com/AFLplusplus/LibAFL) configuration as its underlying fuzzing engine.

See [Trophies](trophies.md) to learn what ExFuzz is capable of.

## What is fuzz testing?

Fuzzing is an effective testing technique that runs your code on carefully generated inputs, mutating each one based on how your code reacts to it (the code it reaches and how often, the values it compares against, how long it runs) into more interesting inputs that explore further, with the eventual goal of crashing or failing your code to find edge cases that hand-written tests and property generators miss.

[How is it different from property-based testing?](property-based-testing.md)

*If you're interested in learning more, see [The Fuzzing Book](https://www.fuzzingbook.org/).*

## Requirements

ExFuzz requires:

* Elixir 1.16+
* Erlang/OTP 26+
* macOS or Linux (x86_64 or arm64, glibc 2.34+ or musl)

## Installation

Add `ex_fuzz` to your dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:ex_fuzz, ">= 0.0.0", only: [:dev, :test]}
  ]
end
```

Then run `mix deps.get` to install it from [Hex](https://hex.pm/packages/ex_fuzz).

> #### Note {: .info}
>
> On unsupported platforms, build ExFuzz from source: install Rust, add `{:rustler, "~> 0.38.0", runtime: false}` to your dependencies, and set `EX_FUZZ_BUILD=1`.

## Quick start

Fuzz tests, defined with `ExFuzz.fuzz/5`, run with the rest of your suite under `mix test`. To run only them:

```sh
mix test --only fuzz
```

To start fuzzing a target, point `mix fuzz` at the test by its line or name:

```sh
mix fuzz test/jason_test.exs:6
mix fuzz test/jason_test.exs:"fuzz Jason never crashes"
```

Failing inputs are saved as [seed corpus](corpus.md#saved-inputs) to `test/fixtures/fuzz/` and replayed by `mix test` from then on.
To save them elsewhere, see [Configuration](configuration.md).

## Next steps

* [Getting started](getting-started.md) - setting up your project for fuzzing.
* [API Reference](api-reference.html) - start writing your first fuzz test.
* [Corpus](corpus.md) - seeds, saved inputs and the cache.
* [Configuration](configuration.md) - options to customize ExFuzz.

## Resources

* [GitHub](https://github.com/Snehil-Shah/ex_fuzz)
* [Examples](https://github.com/Snehil-Shah/ex_fuzz/tree/main/examples)
* [Package](https://hex.pm/packages/ex_fuzz)
* [Releases](https://github.com/Snehil-Shah/ex_fuzz/releases)
* [Issues](https://github.com/Snehil-Shah/ex_fuzz/issues)
* [LICENSE](https://github.com/Snehil-Shah/ex_fuzz/blob/main/LICENSE)
