# The engine's cost per input.
# Run: mix run bench/engine.exs

alias ExFuzz.Engine

{:ok, engine} =
  Engine.new(%{
    coverage_probes: 1,
    cmp_sites: 0,
    tokens: [],
    seeds: [["{}"]],
    max_input_len: 4_096,
    rng_seed: 1
  })

Benchee.run(%{
  "next + report" => fn ->
    Engine.next(engine)
    Engine.report(engine, :ok)
  end
})
