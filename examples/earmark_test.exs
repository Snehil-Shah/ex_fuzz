defmodule EarmarkTest do
  use ExUnit.Case
  use ExFuzz

  fuzz "Earmark never crashes", md <- string(:utf8), gfm <- boolean(), seeds: [{"# Hi", true}] do
    EarmarkParser.as_ast(md, gfm: gfm)
  end
end
