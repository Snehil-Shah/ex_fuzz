defmodule ExFuzz.Fixtures.FuzzTest do
  use ExUnit.Case
  use ExFuzz

  fuzz "finds the planted bug", data <- binary(), seeds: ["AAAA"] do
    SampleDep.Magic.check(data)
  end

  fuzz "finds the planted bug through a helper", data <- binary(), seeds: ["AAAA"] do
    check(data)
  end

  defmodule Checker do
    def check(data), do: SampleDep.Magic.check(data)
  end

  fuzz "finds the planted bug through a module of the test file", data <- binary(), seeds: ["AAAA"] do
    Checker.check(data)
  end

  fuzz "reaches new coverage", data <- binary(), seeds: ["AAAA"] do
    SampleDep.ClauseChain.check(data)
  end

  fuzz "never crashes", data <- binary(), seeds: ["AAAA"] do
    SampleDep.Classifier.classify(data)
  end

  fuzz "is slow", data <- binary(), seeds: ["AAAA"] do
    Process.sleep(100)
    SampleDep.Classifier.classify(data)
  end

  # `:peer` reads bytes 192-255 in the worker node's raw output as control bytes, and "é" holds one.
  fuzz "writes to stderr", data <- binary(), seeds: ["AAAA"] do
    IO.write(:stderr, "é")
    SampleDep.Classifier.classify(data)
  end

  # Calls only Elixir, which is never instrumented.
  fuzz "has nothing to instrument", data <- binary(), seeds: ["AAAA"] do
    byte_size(data)
  end

  fuzz "kills the VM", data <- binary(), seeds: ["AAAA"] do
    SampleDep.Halter.halt(data)
  end

  fuzz "kills the VM with a crash dump", data <- binary(), seeds: ["AAAA"] do
    SampleDep.Halter.halt_with_dump(data)
  end

  fuzz "is killed by a signal", data <- binary(), seeds: ["AAAA"] do
    SampleDep.Halter.kill(data)
  end

  fuzz "fills the atom table", data <- binary(), seeds: ["AAAA"] do
    SampleDep.Atoms.leak(data)
  end

  fuzz "finds a bug behind typed inputs", s <- string(), n <- integer(), x <- float() do
    SampleDep.Typed.check(s, n, x)
  end

  fuzz "finds a bug behind composite inputs", {s, n} <- tuple({string(), integer()}), x <- float() do
    SampleDep.Typed.check(s, n, x)
  end

  describe "in a describe" do
    fuzz "never crashes", data <- binary(), seeds: ["AAAA"] do
      SampleDep.Classifier.classify(data)
    end

    fuzz "never crashes either", data <- binary(), seeds: ["AAAA"] do
      SampleDep.Classifier.classify(data)
    end
  end

  test "not a fuzz test" do
    :ok
  end

  defp check(data), do: SampleDep.Magic.check(data)
end
