defmodule Vxpipe.CallEngine.TestFishLiveWire do
  use GenServer
  alias Vxpipe.Providers.FishAudio.Protocol
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
  def write(pid, frame), do: GenServer.call(pid, {:write, frame})
  def deliver(pid, packet), do: GenServer.call(pid, {:deliver, packet})
  def close(pid), do: GenServer.stop(pid)

  def ready(wire) do
    deliver(wire, %{
      "type" => "session.started",
      "audio" => %{
        "encoding" => "pcm_s16le",
        "sample_rate" => 16000,
        "output_sample_rate" => 24000
      },
      "limits" => %{
        "max_session_s" => 1800,
        "idle_s" => 30,
        "max_text_bytes" => 4096,
        "max_message_bytes" => 131_072
      }
    })
  end

  @impl true
  def init(opts) do
    owner = Keyword.fetch!(opts, :owner)
    options = Keyword.fetch!(opts, :transport_options)
    observer = Keyword.fetch!(options, :observer)
    send(observer, {:live_wire, self()})
    send(owner, {:vxpipe_socket_connected, self()})

    {:ok,
     %{owner: owner, observer: observer, sequence: 0, audio?: Keyword.get(options, :audio, false)}}
  end

  @impl true
  def handle_call({:write, frame}, _, state) do
    {:ok, packet} = Protocol.decode(frame)

    if state.audio? or packet["type"] != "audio",
      do: send(state.observer, {:live_sent, self(), packet})

    {:reply, :ok, state}
  end

  def handle_call({:deliver, packet}, _, state) do
    frame = Protocol.frame(Map.put(packet, "seq", state.sequence))
    send(state.owner, {:vxpipe_fish_live, self(), nil, frame})
    {:reply, :ok, %{state | sequence: state.sequence + 1}}
  end
end
