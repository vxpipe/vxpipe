defmodule Vxpipe.CallEngine.Speech.RestrictedSonic do
  @moduledoc false

  alias Vxpipe.CallEngine.RoomRegistry

  alias Vxpipe.CallEngine.Speech.{
    Models.Sonic,
    Offering,
    RequestTTSProvider,
    RequestTTSSession,
    Synthesis,
    TTSProvider
  }

  @behaviour TTSProvider
  @behaviour RequestTTSProvider

  @id "sonic-3.6-2026-08-27"
  @derive {Inspect, only: [:model]}
  defstruct [:model, :api_key, :voice, :language, :sample_rate, :speech_ref]

  def offerings do
    entry =
      Offering.entry(@id, Sonic, :v3_6_2026_08_27, true,
        encoding: :language,
        languages: ["en"],
        sample_rates: [16_000]
      )

    Offering.direct(:tts, :reader, __MODULE__, [%{entry | upstream: "reader/august"}])
  end

  def speech_protocol,
    do:
      Synthesis.request_protocol(__MODULE__, __MODULE__, {:reader, 1},
        timing: :word,
        sample_rates: [16_000],
        language_source: :parameter,
        named_only: false,
        voice_catalog: __MODULE__
      )

  def valid_encoding?(setting), do: setting == :language
  def filters, do: []
  def list(_, query, _, _), do: Vxpipe.CallEngine.VoiceCatalog.Query.page([voice()], query)
  def get(_, id, _, _), do: {:ok, Enum.find([voice()], &(&1.id == id))}

  defp voice do
    {:ok, [offer]} = offerings()
    %{id: offer.rules.voice_default, name: "Reader", attributes: []}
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
    with {:ok, offer} <- Offering.for_options(__MODULE__, options, @id),
         do: Synthesis.configure(offer, options)
  end

  @impl TTSProvider
  def start_link(options), do: RequestTTSSession.start_link(options, __MODULE__)
  @impl TTSProvider
  defdelegate speak(pid, reference, text), to: RequestTTSSession
  @impl TTSProvider
  defdelegate cancel(pid, reference, playback), to: RequestTTSSession
  @impl TTSProvider
  defdelegate close(pid), to: RequestTTSSession

  @impl RequestTTSProvider
  defdelegate validate_text(text), to: Sonic
  @impl RequestTTSProvider
  def request_configuration(config), do: RequestTTSProvider.configuration(__MODULE__, config)

  def timing, do: :word
  def accepts?(protocol), do: protocol == __MODULE__

  def run(%{api_key: "second"} = config, text, consume) do
    [{pid, _}] = Registry.lookup(RoomRegistry, {__MODULE__, config.model})
    {:ok, offer} = Offering.for_options(__MODULE__, settings(config), @id)
    language = if config.language, do: %{offer.encoding => config.language}, else: %{}
    payload = Map.merge(language, %{engine: offer.upstream, text: text, voice: config.voice})
    send(pid, {:reader_request, :authorized, JSON.encode!(payload)})
    :ok = consume.({:timing, {:word, [{text, 0, 1}]}})
    consume.(<<1, 0>>)
  end

  def run(_, _, _), do: {:error, :invalid_configuration}
end
