defmodule Vxpipe.CallEngine.TestHydraWire do
  use GenServer
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
  def write(wire, {:text, json}), do: GenServer.call(wire, {:write, JSON.decode!(json)})
  def deliver(wire, packet), do: GenServer.call(wire, {:deliver, packet})

  @impl true
  def init(opts) do
    observer = Keyword.fetch!(Keyword.fetch!(opts, :transport_options), :observer)
    send(observer, {:hydra_wire, self()})
    {:ok, {Keyword.fetch!(opts, :owner), observer}}
  end

  @impl true
  def handle_call({:write, packet}, _, {_, observer} = state) do
    send(observer, {:hydra_sent, self(), packet})
    {:reply, :ok, state}
  end

  def handle_call({:deliver, packet}, _, {owner, _} = state) do
    send(owner, {:hydra_frame, self(), nil, {:text, JSON.encode!(packet)}})
    {:reply, :ok, state}
  end
end
