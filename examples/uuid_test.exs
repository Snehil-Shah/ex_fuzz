defmodule UUIDTest do
  use ExUnit.Case
  use ExFuzz

  fuzz "UUID never crashes",
       uuid <- string(:ascii, max_length: 45),
       seeds: ["550e8400-e29b-41d4-a716-446655440000"] do
    UUID.info(uuid)
  end
end
