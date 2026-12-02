# End-to-end throughput.
# Run: mix run bench/throughput.exs

alias ExFuzz.{Engine, Instrument, Runner}

{:ok, %{binaries: binaries, coverage_probes: probes, cmp_sites: cmp_sites, tokens: tokens}} =
  Instrument.instrument(Application.spec(:jason, :modules))

:ok = Instrument.load(binaries)

execs = 10_000

Benchee.run(%{
  "#{execs} inputs" => fn ->
    {:ok, engine} =
      Engine.new(%{
        coverage_probes: probes,
        cmp_sites: cmp_sites,
        tokens: tokens,
        seeds: [["{}"], ["[1]"]],
        max_input_len: 4_096,
        rng_seed: 1
      })

    {:done, _stats} =
      Runner.run(engine, &Jason.decode/1, report_to: self(), timeout: 1_000, max_execs: execs)
  end
})
