# Configuration

ExFuzz reads its configuration from the `:ex_fuzz` key of your project in `mix.exs`:

```elixir
def project do
  [
    app: :my_app,
    ex_fuzz: [
      corpus_dir: "test/fixtures/fuzz",
      cache_dir: "_build/ex_fuzz/corpus",
      crash_dump_dir: "_build/ex_fuzz",
      skip_modules: [MyApp.Native]
    ]
  ]
end
```

## Options

* `:corpus_dir` - directory to store failing inputs as seed corpus. Defaults to `"test/fixtures/fuzz"`.
* `:cache_dir` - directory to cache fuzzing progress. Defaults to `"_build/ex_fuzz/corpus"`.
* `:crash_dump_dir` - directory to store crash dumps during fuzzing. Defaults to `"_build/ex_fuzz"`.
* `:skip_modules` - modules to leave uninstrumented. Defaults to `[]`.
  Add NIF modules here: instrumenting reloads a module, which runs its `on_load` again, and a NIF library refuses to load twice.
  The modules a skipped module calls are still instrumented.

Paths are relative to your project's root.
