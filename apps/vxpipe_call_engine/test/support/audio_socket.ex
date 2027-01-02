defmodule Vxpipe.CallEngine.TestAudioSocket do
  @moduledoc false
  use GenServer

  def start_link(observer), do: GenServer.start_link(__MODULE__, observer)

  @impl true
  def init(observer), do: {:ok, observer}

  @impl true
  def handle_call({:send, frame}, from, observer),
    do: handle_call({:send, frame, nil}, from, observer)

  def handle_call({:send, {:text, payload}, receipt}, _from, observer) do
    send(observer, {:frame, payload, receipt})
    {:reply, :ok, observer}
  end
end
