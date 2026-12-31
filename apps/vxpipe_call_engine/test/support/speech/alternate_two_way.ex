defmodule Vxpipe.CallEngine.Speech.AlternateTwoWay do
  @moduledoc "Unregistered test host with its own wire dialect and model-specific defaults."
  use GenServer

  alias Vxpipe.CallEngine.Speech.{Channel, Event, Models, Offering, TwoWay}

  alias Vxpipe.CallEngine.Speech.AlternateTwoWay.{
    Continuous,
    Delegated,
    NarrowRealtime,
    Realtime,
    Reply,
    Turns
  }

  alias Vxpipe.CallEngine.VoiceCatalog.Query

  def offerings(order \\ :forward) do
    host = %{
      provider: :guest,
      capability: :sts,
      limits: [],
      protocols: [Turns, Continuous, Delegated, NarrowRealtime, Realtime, Reply]
    }

    entries = [
      entry("gemini-live-1", Models.GeminiLive, :live_1, []),
      entry("gemini-4-live", Models.GeminiLive, :live_4,
        controls: ["provider"],
        languages: ["en-US"]
      ),
      entry("gemini-3.8-live", Models.GeminiLive, :live_3_8, []),
      entry("gemini-live-duplex-1", Models.GeminiLive, :duplex_1, protocol: Continuous),
      entry("gpt-live-1", Models.GPTLive, :live_1, protocol: Delegated),
      entry("gpt-live-1.1", Models.GPTLive, :live_1_1,
        protocol: Delegated,
        backend_default: "guest-model"
      ),
      entry("gpt-live-1.2", Models.GPTLive, :live_1_2, protocol: Delegated),
      entry("eleven_realtime_v1_mini", Models.ElevenRealtime, :v1_mini, protocol: Realtime),
      entry("eleven_realtime_v1_max", Models.ElevenRealtime, :v1_max,
        protocol: Realtime,
        languages: ["en"]
      ),
      entry("realtime-1-mini", Models.FishRealtime, :mini_1,
        protocol: NarrowRealtime,
        languages: ["en-US"]
      ),
      entry("live-3", Models.FishLive, :live_3, protocol: Reply)
    ]

    Offering.new(
      host,
      [protocol: Turns],
      if(order == :reverse, do: Enum.reverse(entries), else: entries)
    )
  end

  defp entry(id, model, variant, settings) do
    choice = Offering.entry(id, model, variant, id == "gemini-live-1", settings)
    %{choice | upstream: "alternate/" <> id}
  end

  @transcript_sessions [
    {__MODULE__.InputOnly, "test-input-only", Models.GeminiLive, :live_1},
    {__MODULE__.OutputOnly, "test-output-only", Models.GeminiLive, :live_1},
    {__MODULE__.AudioOnly, "test-audio-only", Models.GeminiLive, :live_1},
    {__MODULE__.AssistedInput, "test-assisted-input", Models.FishLive, :live_3},
    {__MODULE__.AssistedOutput, "test-assisted-output", Models.FishLive, :live_3},
    {__MODULE__.AssistedAudio, "test-assisted-audio", Models.FishLive, :live_3},
    {__MODULE__.Assisted, "test-assisted", Models.FishLive, :live_3}
  ]

  defdelegate recognizers(), to: Vxpipe.CallEngine.Speech.BufferedRecognition, as: :offerings

  def selection_only do
    {:ok,
     Enum.flat_map(@transcript_sessions, fn {session, _id, _model, _variant} ->
       {:ok, offers} = entries(session)
       offers
     end)}
  end

  for {session, id, model, variant} <- @transcript_sessions do
    def entries(unquote(session)) do
      Offering.direct(:sts, :google, unquote(session), [
        Offering.entry(unquote(id), unquote(model), unquote(variant), true)
      ])
    end
  end

  def entries(session) do
    with {:ok, all} <- offerings(), do: {:ok, Enum.filter(all, &(&1.session == session))}
  end

  def filters, do: []
  def list(scope, query, _, _), do: Query.page([voice(scope)], query)
  def get(scope, id, _, _), do: {:ok, Enum.find([voice(scope)], &(&1.id == id))}

  defp voice(%{model: id}) do
    {:ok, offer} = Offering.for_options(__MODULE__, [model: id], nil)
    %{id: offer.rules.voice_default, name: "Guest", attributes: []}
  end

  def configure(session, options) do
    with {:ok, offer} <- Offering.for_options(session, options, nil),
         do: TwoWay.configure(offer, options)
  end

  def prepare(protocol, options) do
    with true <- Offering.keywords?(options),
         {key, public} when is_binary(key) <- Keyword.pop(options, :api_key),
         {:ok, offer} <- Offering.for_options(protocol, public, nil),
         {:ok, _settings} <- TwoWay.validate(offer, public) do
      {:ok,
       struct!(protocol, model: offer.id, public: public, api_key: key, wire: offer.upstream)}
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  # End-to-end tests supply only public WebRTC and Flow options. Receive their
  # setup on a per-tenant test process without overriding the session transport.
  def observe(tenant) do
    {:ok, _} = Registry.register(Vxpipe.CallEngine.RoomRegistry, {__MODULE__, tenant}, nil)
    :ok
  end

  defp observer(private) do
    Keyword.get_lazy(Keyword.get(private, :wire_options, []), :observer, fn ->
      binding = Keyword.fetch!(private, :speech_binding)
      [{pid, _}] = Registry.lookup(Vxpipe.CallEngine.RoomRegistry, {__MODULE__, binding.tenant})
      pid
    end)
  end

  @impl true
  def init(options) do
    channel = options |> Keyword.fetch!(:channel) |> GenServer.whereis()
    private = Keyword.fetch!(options, :private)
    config = Keyword.fetch!(private, :config)
    observer = observer(private)
    :ok = config.__struct__.validate(config)
    :ok = Channel.bind(channel)
    send(observer, {:alternate_setup, self(), config.wire, config.system_prompt})

    {:ok,
     %{
       channel: channel,
       observer: observer,
       wire: config.wire,
       protocol: config.__struct__,
       control: config.public[:turn_control]
     }}
  end

  @impl true
  def handle_info({:accepted, wire}, %{wire: wire} = state) do
    :ok = Event.emit(state.channel, :ready, readiness: :provider_acknowledged)
    {:noreply, state}
  end

  def handle_info({:vxpipe_speech_output, channel, turn, ref}, state) do
    send(state.observer, {:sts_output_permitted, self(), channel, turn, ref})
    {:noreply, state}
  end

  def handle_info({:vxpipe_speech_output_drain, _} = message, state) do
    send(state.observer, message)
    {:noreply, state}
  end

  def handle_info({:vxpipe_speech_output_settled, _, _, _, _} = message, state) do
    send(state.observer, message)
    {:noreply, state}
  end

  def handle_info({:vxpipe_speech_credit, _, _, _, _} = message, state) do
    send(state.observer, message)
    {:noreply, state}
  end

  @impl true
  def handle_call({:emit, kind, fields}, _from, state),
    do: {:reply, Event.emit(state.channel, kind, fields), state}

  def handle_call({:output, reference, pcm}, _from, state),
    do: {:reply, Channel.submit(state.channel, reference, pcm), state}

  def handle_call({:input, ctx, {:activity, boundary}}, _, %{control: "external"} = state),
    do: notify(state, :alternate_activity, ctx, boundary)

  def handle_call({:input, ctx, {:opening, _, opening}}, _, state),
    do: notify(state, :alternate_opening, ctx, opening)

  def handle_call({:input, ctx, {:platform_event, _, event}}, _, %{protocol: protocol} = state)
      when protocol in [Turns, Delegated, NarrowRealtime, Realtime],
      do: notify(state, :alternate_notice, ctx, event.event)

  def handle_call({:input, ctx, {:llm_reply, action}}, _, %{protocol: protocol} = state)
      when protocol in [Reply, __MODULE__.AssistedInput],
      do: notify(state, :alternate_reply, ctx, action)

  def handle_call({:input, ctx, {:audio, pcm}}, _, state),
    do: notify(state, :alternate_input, ctx, pcm)

  def handle_call({:input, _, _}, _, state), do: {:reply, {:error, :unsupported_operation}, state}

  defp notify(state, kind, context, payload) do
    send(state.observer, {kind, self(), context, payload})
    {:reply, :ok, state}
  end
end
