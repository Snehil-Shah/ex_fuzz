defmodule ExFuzz.ScopeTest do
  use ExUnit.Case, async: true

  alias ExFuzz.Scope
  alias SampleDep.Scope.{Captured, Entry, Leaf, Middle}

  test "follows direct calls and captures, recursively, through the dependencies", context do
    _ = &Entry.run/1

    assert Enum.sort(Scope.modules(__MODULE__, context.test, [])) ==
             [Captured, Entry, Leaf, Middle]
  end

  test "never takes excluded modules, or follows calls through them", context do
    _ = &Entry.run/1
    opts = [include: [Middle], exclude: [Middle]]
    assert Enum.sort(Scope.modules(__MODULE__, context.test, opts)) == [Captured, Entry]
  end

  test "takes included modules, and follows their calls", context do
    assert Enum.sort(Scope.modules(__MODULE__, context.test, include: [Entry, String, :lists])) ==
             [Captured, Entry, Leaf, Middle, String, :lists]
  end

  test "never takes ex_fuzz's own modules", context do
    # The fuzzer can't probe itself.
    _ = &ExFuzz.Executor.run/3
    assert Scope.modules(__MODULE__, context.test, include: [ExFuzz.Executor]) == []
  end

  test "never takes Elixir's or OTP's modules unless included", context do
    _ = [&Enum.sort/1, &:lists.reverse/1]
    assert Scope.modules(__MODULE__, context.test, []) == []
    opts = [include: [Enum, :lists]]
    assert Enum.sort(Scope.modules(__MODULE__, context.test, opts)) == [Enum, :lists]
  end

  defmodule Checker do
    def check(data), do: SampleDep.Magic.check(data)
  end

  test "follows a fuzz test's calls through its file's helpers and modules", context do
    alias SampleDep.ClauseChain, as: P
    import SampleDep.Classifier, only: [classify: 1]

    _ = [&P.check/1, &classify/1, &SampleDep.Halter.halt/1, &helper/1, &Checker.check/1]

    assert Enum.sort(Scope.modules(__MODULE__, context.test, [])) == [
             SampleDep.Classifier,
             SampleDep.ClauseChain,
             SampleDep.Halter,
             SampleDep.Magic,
             SampleDep.Nesting
           ]
  end

  defp helper(data), do: SampleDep.Nesting.check(data)
end
