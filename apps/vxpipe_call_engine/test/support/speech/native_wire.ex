defmodule Vxpipe.CallEngine.Speech.NativeWire do
  @moduledoc false
  use GenServer

  def start_link(options), do: GenServer.start_link(__MODULE__, options)
  def configure(pid, message), do: GenServer.call(pid, {:configure, message})
  def send_audio(pid, audio), do: GenServer.call(pid, {:audio, audio})
  def finish_input(pid), do: GenServer.call(pid, :finish_input)

  @impl true
  def init(options) do
    observer = options |> Keyword.fetch!(:transport_options) |> Keyword.fetch!(:observer)
    owner = Keyword.fetch!(options, :owner)

    host =
      options
      |> Keyword.fetch!(:connection)
      |> Map.fetch!(:url)
      |> URI.parse()
      |> Map.fetch!(:host)

    send(observer, {:native_connected, self(), owner, host})
    send(owner, {:vxpipe_socket_connected, self()})
    {:ok, observer}
  end

  @impl true
  def handle_call(action, _from, observer) do
    send(observer, {:native_sent, self(), action})
    {:reply, :ok, observer}
  end
end
