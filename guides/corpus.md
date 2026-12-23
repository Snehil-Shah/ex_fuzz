# Corpus

A fuzz test's corpus is the set of inputs it keeps, used as the base for mutation and as a regression suite that grows with each finding. It comes from three places.

## Seeds

The `:seeds` you give a fuzz test are example inputs. `mix fuzz` runs and uses them as the base for mutation.

```elixir
fuzz "Jason never crashes", data <- binary(), seeds: ["{}", "[1]"] do
```

> #### What makes a good seed? {: .tip}
>
> Use multiple small and diverse inputs as your initial seeds.
> Since mutation starts from them, a few short inputs that each show one feature reach more code, sooner, than one big input that has them all.

## Saved inputs

When a run fails, `mix fuzz` saves the failing inputs as seed corpus to [`:corpus_dir`](configuration.md#options):

```
** (ExFuzz.Error) got RuntimeError (boom)
input: "[1,"
file:  test/fixtures/fuzz/JasonTest/Jason_never_crashes/616b86e4dec8d1b7
rerun: mix test test/jason_test.exs:6
```

From then on, `mix test` replays it with the seeds, and fails until the bug is fixed:

```
** (ExFuzz.Error) got RuntimeError (boom)
seed:  "[1,"
file:  test/fixtures/fuzz/JasonTest/Jason_never_crashes/616b86e4dec8d1b7
```

Each test has its own directory, named after its module and test name. Each file is plain text starting with the version of the corpus file format followed by one line per input of the test.

> #### Commit your corpus {: .tip}
>
> Commit your corpus directory with your tests. The inputs saved there keep failing `mix test` until the bug is fixed and keep growing your regression suite.

## Cache

While fuzzing, inputs that reach new code are cached in [`:cache_dir`](configuration.md#options) (`_build/ex_fuzz/corpus/` by default) to save local progress. The next `mix fuzz` starts from them, so it picks up where the last run left off. `mix test` doesn't use the cache, and you shouldn't commit it, as it can grow large.
