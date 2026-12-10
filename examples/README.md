# Examples

> Examples don't lie.

This directory hosts examples of working with ExFuzz. Run a fuzz test like any other test:

```sh
mix test examples/jason_test.exs
```

Or start fuzzing it, by line or name:

```sh
mix fuzz examples/jason_test.exs:6
mix fuzz examples/jason_test.exs:"fuzz Jason never crashes"
```

You would usually run fuzzing sessions on a nightly or weekly schedule. [`fuzz.yml`](fuzz.yml) is an example GitHub Actions workflow that runs fuzzing sessions per target twice a week (or on demand), keeping each test's corpus between sessions and opening a pull request for each new failing fixture.
