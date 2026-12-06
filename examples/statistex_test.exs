defmodule StatistexTest do
  use ExUnit.Case
  use ExFuzz

  fuzz "Statistex never crashes",
       samples <- list_of(float(), min_length: 1, max_length: 32),
       seeds: [[1.0, 2.5, 4.0]] do
    Statistex.statistics(samples)
  end
end
