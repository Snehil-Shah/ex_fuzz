defmodule SampleDep.Server do
  @moduledoc false

  # Raises in a server process, on calls with inputs starting with "CALL".

  use GenServer

  def check(input) do
    {:ok, pid} = GenServer.start(__MODULE__, nil)
    reply = GenServer.call(pid, input)
    GenServer.stop(pid)
    reply
  end

  @impl GenServer
  def init(nil), do: {:ok, nil}

  @impl GenServer
  def handle_call(input, _from, state), do: {:reply, c(input), state}

  defp c(<<?C, rest::binary>>), do: a(rest)
  defp c(_), do: :ok

  defp a(<<?A, rest::binary>>), do: l(rest)
  defp a(_), do: :ok

  defp l(<<?L, rest::binary>>), do: ll(rest)
  defp l(_), do: :ok

  defp ll(<<?L, _::binary>>), do: raise("server")
  defp ll(_), do: :ok
end
