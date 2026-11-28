defmodule SampleDep.Loop do
  @moduledoc false

  # Loops forever on inputs starting with "L".

  def check(<<?L, _::binary>>), do: loop()
  def check(_), do: :ok

  defp loop, do: loop()
end
