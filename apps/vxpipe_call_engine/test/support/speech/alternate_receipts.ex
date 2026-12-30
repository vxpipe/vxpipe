defmodule Vxpipe.CallEngine.Speech.AlternateReceipts do
  @moduledoc false

  use GenServer

  alias Vxpipe.CallEngine.Speech.{
    Channel,
    Event,
    Models.FluxTTS,
    Offering,
    PersistentTTSProvider,
    Synthesis,
    TTSProvider
  }

  alias Vxpipe.CallEngine.TestTextToSpeechTransport, as: Wire
  alias Vxpipe.CallEngine.VoiceCatalog.Query

  @behaviour TTSProvider
  @behaviour PersistentTTSProvider
  @derive {Inspect, only: [:model]}
  defstruct [:model, :sample_rate, :voice, :api_key, :speech_ref]

  def offerings do
    entry =
      Offering.entry("relay_flux", FluxTTS, :english, true,
        named_only: true,
        sample_rates: [16_000]
      )

    Offering.direct(:tts, :relay, __MODULE__, [%{entry | upstream: "reader/en"}])
  end

  @impl PersistentTTSProvider
  def stream do
    %{
      protocol: __MODULE__,
      transport: {:persistent, Wire},
      completion: :speech_completed,
      timing: :receipt,
      interruption: :interrupt,
      readiness: :provider_acknowledged,
      usage_label: :relay_flux
    }
  end

  def speech_protocol do
    Synthesis.persistent_protocol(__MODULE__, {:relay_tts, 1},
      sample_rates: [16_000],
      language_source: :voice,
      named_only: true,
      voice_catalog: __MODULE__
    )
  end

  def filters, do: []
  def list(_, query, _, _), do: Query.page(voices(), query)
  def get(_, id, _, _), do: {:ok, Enum.find(voices(), &(&1.id == id))}

  defp voices do
    {:ok, [offer]} = offerings()

    for id <- offer.rules.voice_names,
        do: %{id: id, name: FluxTTS.voice_label(id), attributes: []}
  end

  def new(options) do
    {key, public} = Keyword.pop!(options, :api_key)

    with {:ok, descriptor} <- configure(public),
         do: {:ok, struct!(__MODULE__, Map.put(descriptor.settings, :api_key, key))}
  end

  defdelegate settings(config), to: Synthesis, as: :voice_settings
  @impl TTSProvider
  def models, do: Offering.models(__MODULE__)
  @impl TTSProvider
  def configure(options) do
    with {:ok, [offer]} <- offerings(), do: Synthesis.configure(offer, options)
  end

  @impl TTSProvider
  def start_link(options), do: TTSProvider.start_link(__MODULE__, options)
  @impl TTSProvider
  def speak(pid, ref, text), do: GenServer.call(pid, {:speak, ref, text}, 5_000)
  @impl TTSProvider
  def cancel(pid, ref, playback),
    do: GenServer.call(pid, {:cancel, ref, playback.request_played_ms}, 5_000)

  @impl TTSProvider
  def close(pid), do: GenServer.call(pid, :close, 5_000)

  @impl GenServer
  def init(options) do
    channel = options |> Keyword.fetch!(:channel) |> GenServer.whereis()
    private = Keyword.fetch!(options, :private)
    config = Keyword.fetch!(private, :config)
    :ok = Channel.bind(channel)
    Wire = Keyword.fetch!(private, :wire_module)
    "offline-fixture" = config.api_key
    connection = {:relay, Offering.upstream(__MODULE__, config.model), config.voice, :matched}

    {:ok, wire} =
      Wire.start_link(
        owner: self(),
        connection: connection,
        transport_options: Keyword.fetch!(private, :wire_options)
      )

    {:ok, %{channel: channel, wire: wire, request: nil, credit: nil, stopping?: false}}
  end

  @impl GenServer
  def handle_call({:speak, ref, text}, _, %{request: nil} = state) do
    :ok = Wire.send_control(state.wire, {:read, ref, text})

    :ok =
      Event.emit(state.channel, :input_submitted,
        request_ref: ref,
        provenance: :provider_reported
      )

    {:reply, :ok, %{state | request: ref}}
  end

  def handle_call({:cancel, ref, played}, _, %{request: ref} = state) do
    :ok = Wire.send_control(state.wire, {:stop, ref, played})
    {:reply, :ok, %{state | stopping?: true}}
  end

  def handle_call(:close, _, state), do: {:stop, :normal, Wire.close(state.wire), state}

  @impl GenServer
  def handle_info({:vxpipe_tts_transport, wire, {:control, :connected}}, %{wire: wire} = state) do
    :ok = Event.emit(state.channel, :ready, readiness: :provider_acknowledged)
    {:noreply, state}
  end

  def handle_info(
        {:vxpipe_tts_transport, wire, {:audio, id, bytes}},
        %{wire: wire, credit: nil} = state
      ) do
    {:ok, credit} = Channel.submit(state.channel, state.request, bytes)
    {:noreply, %{state | credit: {id, credit}}}
  end

  def handle_info(
        {:vxpipe_tts_transport, wire, {:control, {:stopped, ref, heard, remaining}}},
        %{wire: wire, request: ref, stopping?: true} = state
      ) do
    Channel.timing(state.channel, ref, {:receipt, heard, remaining})
    :ok = Event.emit(state.channel, :cancelled, request_ref: ref)
    {:noreply, %{state | request: nil, stopping?: false}}
  end

  def handle_info(
        {:vxpipe_tts_transport, wire, {:control, {:finished, ref}}},
        %{wire: wire, request: ref, stopping?: false} = state
      )
      when is_reference(ref) do
    :ok = Event.emit(state.channel, :completed, request_ref: ref)
    {:noreply, %{state | request: nil}}
  end

  def handle_info({:vxpipe_tts_transport, wire, {:control, _stale}}, %{wire: wire} = state),
    do: {:noreply, state}

  def handle_info(message, %{credit: {id, credit}} = state) do
    :ok = TTSProvider.credit(message, state.channel, state.request, credit)
    send(state.wire, {:vxpipe_tts_audio_result, self(), id, :ok})
    {:noreply, %{state | credit: nil}}
  end
end
