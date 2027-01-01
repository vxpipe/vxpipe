defmodule Vxpipe.CallEngine.Speech.AlternateRecognition do
  @moduledoc false
  use GenServer

  alias Vxpipe.CallEngine.Speech.{Channel, Event, Models, NativeWire, Offering, Recognition}
  alias Vxpipe.CallEngine.Speech.{SessionTree, STTProvider}

  @behaviour STTProvider
  @derive {Inspect, only: [:model]}
  defstruct [:model, :public, :api_key, :speech_ref]

  # These declaration rows are deliberately independent of the installed catalog.
  @variants [
    {"assemblyai-stt-3-7-realtime-agent", Models.AssemblyAIRealtimeAgent, :v3_7,
     __MODULE__.Agent},
    {"ink-2", Models.Ink, :v2, __MODULE__},
    {"ink-preview", Models.Ink, :preview, __MODULE__},
    {"scribe_v2_realtime", Models.Scribe, :realtime_v2, __MODULE__.Scribe},
    {"scribe_v3_live", Models.Scribe, :live_v3, __MODULE__.Scribe},
    {"transcribe-stream-1", Models.FishTranscribe, :stream_1, __MODULE__.Automatic},
    {"gemini-3.5-transcribe-live", Models.GeminiTranscribe, :live_3_5, __MODULE__.Gemini},
    {"inworld/inworld-stt-1", Models.InworldSTT, :v1, __MODULE__.TurnDetection},
    {"voxtral-mini-transcribe-realtime-3-1", Models.VoxtralTranscribe, :mini_3_1,
     __MODULE__.Voxtral},
    {"voxtral-mini-transcribe-realtime-3-0", Models.VoxtralTranscribe, :mini_3,
     __MODULE__.Voxtral},
    {"morse", Models.MorseSTT, :local, __MODULE__.Morse},
    {"morse_stt_v1", Models.MorseSTT, :v1, __MODULE__.Automatic},
    {"saaras:v4", Models.Saaras, :v4, __MODULE__.TurnDetection}
  ]

  def offerings(order \\ :forward) do
    default = Offering.entry("automatic", Models.SonioxSTT, :v6, true)

    entries =
      for {id, model, variant, protocol} <- @variants do
        entry = Offering.entry("alt-" <> id, model, variant, false, protocol: protocol)
        %{entry | upstream: "private/" <> id}
      end

    all = [%{default | upstream: "alt/v6"} | entries]
    protocols = Enum.uniq(for {_, _, _, protocol} <- @variants, do: protocol)
    host = %{provider: :alternate, capability: :stt, limits: [], protocols: protocols}

    defaults = [
      protocol: __MODULE__,
      controls: [],
      max_hints: 0,
      vad: false,
      sample_rates: [16_000]
    ]

    Offering.new(host, defaults, if(order == :reverse, do: Enum.reverse(all), else: all))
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

  def new(options), do: prepare(__MODULE__, options)

  def prepare(protocol, options) do
    with {:ok, _} <- configure(Keyword.delete(options, :api_key)),
         {:ok, key} <- Keyword.fetch(options, :api_key) do
      {:ok,
       struct!(protocol,
         model: Keyword.fetch!(options, :model),
         public: Keyword.delete(options, :api_key),
         api_key: key
       )}
    end
  end

  def settings(%{public: options}), do: options
  def settings(%{options: options, model: model}), do: Keyword.put(options, :model, model)
  def settings(public), do: Map.to_list(public)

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
    state = %{channel: channel, wire: wire, upstream: upstream, settings: Map.new(config.public)}
    {:ok, state, {:continue, {SessionTree.providers(allocation), child}}}
  end

  @impl GenServer
  def handle_continue({supervisor, child}, state) do
    {:ok, peer} = DynamicSupervisor.start_child(supervisor, child)
    {:noreply, Map.put(state, :peer, peer)}
  end

  @impl GenServer
  def handle_info({:vxpipe_socket_connected, peer}, %{peer: peer} = state) do
    :ok =
      state.wire.configure(peer, %{"recognizer" => state.upstream, "settings" => state.settings})

    :ok = Event.emit(state.channel, :ready, readiness: :initialized)
    {:noreply, state}
  end

  def handle_info({:host_final, peer, upstream, text}, %{peer: peer, upstream: upstream} = state) do
    turn = make_ref()
    :ok = Event.emit(state.channel, :speech_started, turn_ref: turn)

    :ok =
      Event.emit(state.channel, :turn_ended,
        turn_ref: turn,
        text: text,
        endpointing: :provider_gap
      )

    {:noreply, state}
  end

  @impl GenServer
  def handle_call({:audio, pcm}, _from, state) do
    {:reply, state.wire.send_audio(state.peer, pcm), state}
  end
end
