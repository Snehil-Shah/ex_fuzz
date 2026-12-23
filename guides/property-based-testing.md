# Fuzzing vs property-based testing

> They look syntactically similar, but they are designed to do different things.

Property-based testing is a *sampling-based* approach that checks a property against a fixed number of random inputs to see if it generally holds, usually running alongside your tests in a few seconds. Fuzzing is an *investigative, mission-driven* approach with the goal of crashing or failing your code: it watches how your code reacts to every input, builds on the ones that reach something new, and runs for minutes or hours, or even days, generating inputs that random sampling practically never draws.

## What do they run?

A property test draws each input at random from its generators. A fuzzer watches how your code reacts to each input (the code it reaches and how often, the values it compares against, how long it runs) and mutates the inputs that did something different to explore further.

Because each new input builds on what earlier ones reached, a fuzzer penetrates deeper into your code as its corpus grows, past the nested branches and checks that random inputs rarely get through. Take this clause, for example:

```elixir
def parse(<<"EXF", version, rest::binary>>) when version >= 2 do
```

A random binary starts with `"EXF"` about once in 16.7 million tries. A fuzzer sees `parse/1` compare its input against `"EXF"`, puts those bytes into a new input, and reaches the clause within a few inputs.

ExFuzz uses a state-of-the-art [LibAFL](https://github.com/AFLplusplus/LibAFL) configuration as its underlying fuzzing engine for these mutations, feedback loops, and scheduling.

*If you're curious about the techniques fuzzing uses as part of its mutation strategies, see [The Fuzzing Book](https://www.fuzzingbook.org/).*

## How long do they run?

Property tests are meant to run with every `mix test`: [StreamData](https://github.com/whatyouhide/stream_data) checks 100 inputs per property by default. Fuzzing pays off over minutes or hours, or even days per session, across millions to billions of inputs, so `mix fuzz` runs one fuzz test for as long as you let it, usually on a nightly or weekly schedule (see the [examples](https://github.com/Snehil-Shah/ex_fuzz/tree/main/examples) for a GitHub Actions workflow). The inputs that fail are then saved as fixtures that `mix test` replays, keeping your tests fast and deterministic.

## What do they keep?

A property test starts fresh on every run, by design: each run is a new random sample, and a failure is reproduced from its seed. A fuzzer keeps a [corpus](corpus.md): every input that failed is saved as a regression suite that is replayed by `mix test` from then on, and the inputs that reached new code are cached, so the next `mix fuzz` picks up where the last one left off: no progress is lost, and the targets keep getting stronger over time.

## What do you need?

**Both**. Property tests check invariants on every run, across your whole codebase. Fuzz tests go deep on code that takes untrusted or structured input, such as parsers, decoders, protocols and templates, where bugs hide behind specific values, to be run in longer fuzzing sessions.

*If you're curious about the efficacy of these fuzzing techniques, see [Trophies](trophies.md).*
