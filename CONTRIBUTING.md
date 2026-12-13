# Contributing

Thanks for your interest in contributing to ExFuzz! Issues and pull requests are welcome. For larger changes, please open an issue titled `[RFC]: ...` first to discuss the approach.

## Setup

Install the required tools using any `.tool-versions` manager (I use [zxcv](https://github.com/Snehil-Shah/zxcv)).

```sh
zxcv install
```

ExFuzz's engine is a Rust NIF built from source during development, so you need Rust as well as Erlang and Elixir.

```sh
mix deps.get
mix test
cargo test
```

CI tests on Elixir 1.16 with OTP 26, the oldest supported, and on the versions in `.tool-versions`.

## Checks

CI runs these, so it helps to run them before opening a pull request:

```sh
mix format --check-formatted
mix compile --warnings-as-errors
mix credo
mix dialyzer
mix docs --warnings-as-errors
mix test
cargo fmt --check
cargo clippy --all-targets -- -D warnings
cargo test
```

## Commit messages

The project uses standard [conventional commits](https://www.conventionalcommits.org/en/v1.0.0/) in the `type: summary` format. `feat`, `fix`, and `perf` become part of the release changelog. To mark any breaking changes, use `type!: summary` with a `!`. Other commit types like `refactor`, `test`, `chore`, `docs`, `build`, and `ci` should be used for non-user facing work like housekeeping and documentation, and are excluded from the release changelog.

## Project conventions

The project favours focused, well-abstracted modules with clear boundaries: keep logic where it belongs and avoid leaking details across modules. Use code annotations like `NOTE:`, `WARNING:`, `TODO:`, `FIXME:`, and `HACK:` wherever required, so various decisions and action items remain parseable. There aren't any stricter conventions yet, so try to follow what you already see around the codebase.