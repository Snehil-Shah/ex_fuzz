# Configuration

ExFuzz reads its configuration from the `:ex_fuzz` key of your project in `mix.exs`:

```elixir
def project do
  [
    app: :my_app,
    ex_fuzz: [
      corpus_dir: "test/fixtures/fuzz",
      cache_dir: "_build/ex_fuzz/corpus",
      crash_dump_dir: "_build/ex_fuzz"
    ]
  ]
end
```

## Options

* `:corpus_dir` - directory to store failing inputs as seed corpus. Defaults to `"test/fixtures/fuzz"`.
* `:cache_dir` - directory to cache fuzzing progress. Defaults to `"_build/ex_fuzz/corpus"`.
* `:crash_dump_dir` - directory to store crash dumps during fuzzing. Defaults to `"_build/ex_fuzz"`.
* `:exclude` - modules to never instrument. ExFuzz also does not follow calls through them. Defaults to `[]`.

Paths are relative to your project's root.

## Excluding modules

ExFuzz instruments your project's modules and every module they call in your dependencies. Exclude a module when instrumenting it fails or is not useful, such as a generated lookup table with tens of thousands of clauses:

```elixir
ex_fuzz: [exclude: [:idna_data]]
```
