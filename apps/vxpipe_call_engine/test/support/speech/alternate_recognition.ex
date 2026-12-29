defmodule Vxpipe.CallEngine.Speech.AlternateRecognition do
  @moduledoc false
  use GenServer

  alias Vxpipe.CallEngine.Speech.{Channel, Event, Models, NativeWire, Offering, Recognition}
  alias Vxpipe.CallEngine.Speech.{SessionTree, STTProvider}

  @behaviour STTProvider
  @derive {Inspect, only: [:model]}
  defstruct [:model, :api_key, :speech_ref]

  def offerings do
    entry =
      Offering.entry("automatic", Models.SonioxSTT, :v6, true,
        controls: [],
        max_hints: 0,
        vad: false
      )

    Offering.direct(:stt, :alternate, __MODULE__, [%{entry | upstream: "alt/v6"}])
  end

  def speech_protocol do
    %{
      capability: :stt,
      session: __MODULE__,
      input: Recognition,
      transport: {:wire, NativeWire},
      auth: :api_key,
      controls: [],
      max_hints: 0,
      vad: false,
      boundary: :cumulative,
      provenance: :locally_measured,
      readiness: :initialized,
      endpointing: :provider_gap
    }
  end

  def wire_contract, do: [start_link: 1, configure: 2, send_audio: 2]

  def new(options) do
    with {:ok, _} <- configure(Keyword.delete(options, :api_key)),
         {:ok, key} <- Keyword.fetch(options, :api_key) do
      {:ok, %__MODULE__{model: Keyword.fetch!(options, :model), api_key: key}}
    end
  end

  def settings(config), do: [model: config.model]

  @impl STTProvider
  def models, do: Offering.models(__MODULE__)

  @impl STTProvider
  def configure(options) do
    with {:ok, offer} <- Offering.for_options(__MODULE__, options, "automatic"),
         do: Recognition.configure(offer, options)
  end

  @impl STTProvider
  def start_link(options), do: STTProvider.start_link(__MODULE__, options)

  @impl STTProvider
  def push_audio(pid, audio), do: GenServer.call(pid, {:audio, audio})

  @impl STTProvider
  def close(pid), do: GenServer.stop(pid, :normal, 5_000)

  @impl GenServer
  def init(options) do
    allocation = Keyword.fetch!(options, :allocation)
    channel = options |> Keyword.fetch!(:channel) |> GenServer.whereis()
    private = Keyword.fetch!(options, :private)
    config = Keyword.fetch!(private, :config)
    wire = Keyword.fetch!(private, :wire_module)
    upstream = Keyword.fetch!(private, :speech_binding).offer.upstream
    connection = %{url: "wss://example.invalid/transcribe", token: config.api_key}

    init = [
      owner: self(),
      connection: connection,
      transport_options: Keyword.fetch!(private, :wire_options)
    ]

    child = %{id: wire, start: {wire, :start_link, [init]}, restart: :temporary}
    :ok = Channel.bind(channel)
    state = %{channel: channel, wire: wire, upstream: upstream}
    {:ok, state, {:continue, {SessionTree.providers(allocation), child}}}
  end

  @impl GenServer
  def handle_continue({supervisor, child}, state) do
    {:ok, peer} = DynamicSupervisor.start_child(supervisor, child)
    {:noreply, Map.put(state, :peer, peer)}
  end

  @impl GenServer
  def handle_info({:vxpipe_socket_connected, peer}, %{peer: peer} = state) do
    :ok = state.wire.configure(peer, %{"recognizer" => state.upstream})
    :ok = Event.emit(state.channel, :ready, readiness: :initialized)
    {:noreply, state}
  end

  @impl GenServer
  def handle_call({:audio, pcm}, _from, state) do
    {:reply, state.wire.send_audio(state.peer, pcm), state}
  end
end
