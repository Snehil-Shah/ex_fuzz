# ExFuzz

[![Hex Version](https://img.shields.io/hexpm/v/ex_fuzz.svg)](https://hex.pm/packages/ex_fuzz)
[![Hex Docs](https://img.shields.io/badge/docs-hexpm-blue.svg)](https://hexdocs.pm/ex_fuzz)
[![License](https://img.shields.io/hexpm/l/ex_fuzz.svg)](https://github.com/Snehil-Shah/ex_fuzz/blob/main/LICENSE)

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

See [Trophies](https://hexdocs.pm/ex_fuzz/trophies.html) to learn what ExFuzz is capable of.

## What is fuzz testing?

Fuzzing is an effective testing technique that runs your code on carefully generated inputs, mutating each one based on how your code reacts to it (the code it reaches and how often, the values it compares against, how long it runs) into more interesting inputs that explore further, with the eventual goal of crashing or failing your code to find edge cases that hand-written tests and property generators miss.

[How is it different from property-based testing?](https://hexdocs.pm/ex_fuzz/property-based-testing.html)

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

> [!NOTE]
> On unsupported platforms, build ExFuzz from source: install Rust, add `{:rustler, "~> 0.38.0", runtime: false}` to your dependencies, and set `EX_FUZZ_BUILD=1`.

## Quick start

Fuzz tests, defined with the [`fuzz`](https://hexdocs.pm/ex_fuzz/ExFuzz.html#fuzz/5) macro, run with the rest of your suite under `mix test`. To run only them:

```sh
mix test --only fuzz
```

To start fuzzing a target, point `mix fuzz` at the test by its line or name:

```sh
mix fuzz test/jason_test.exs:6
mix fuzz test/jason_test.exs:"fuzz Jason never crashes"
```

Failing inputs are saved as [seed corpus](https://hexdocs.pm/ex_fuzz/corpus.html#saved-inputs) to `test/fixtures/fuzz/` and replayed by `mix test` from then on.

See the [full documentation](https://hexdocs.pm/ex_fuzz) for API reference, guides, configuration, and more.

## Resources

* [Documentation](https://hexdocs.pm/ex_fuzz)
* [Examples](https://github.com/Snehil-Shah/ex_fuzz/tree/main/examples)
* [Package](https://hex.pm/packages/ex_fuzz)
* [Releases](https://github.com/Snehil-Shah/ex_fuzz/releases)
* [Issues](https://github.com/Snehil-Shah/ex_fuzz/issues)
* [Contributing](https://github.com/Snehil-Shah/ex_fuzz/blob/main/CONTRIBUTING.md)
* [LICENSE](https://github.com/Snehil-Shah/ex_fuzz/blob/main/LICENSE)
