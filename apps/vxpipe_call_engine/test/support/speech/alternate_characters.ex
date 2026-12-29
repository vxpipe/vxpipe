defmodule Vxpipe.CallEngine.Speech.AlternateCharacters do
  @moduledoc false

  alias Vxpipe.CallEngine.RoomRegistry

  alias Vxpipe.CallEngine.Speech.{
    ContextTTSProvider,
    ContextTTSSession,
    Models,
    Offering,
    Synthesis,
    TTSProvider
  }

  alias Vxpipe.CallEngine.VoiceCatalog.Query

  @behaviour TTSProvider
  @behaviour ContextTTSProvider
  @derive {Inspect, only: [:model]}
  defstruct [:model, :sample_rate, :voice, :language, :api_key, :speech_ref]

  @variants [
    {"eleven_flash_v2_5", Models.ElevenTTS, :flash_v2_5, [languages: ["es"]]},
    {"eleven_multilingual_v2", Models.ElevenTTS, :multilingual_v2, [sample_rates: [16_000]]},
    {"tts-rt-v2", Models.SonioxTTS, :v2, [sample_rates: [16_000], languages: ["en", "fr"]]}
  ]

  def offerings do
    entries =
      for {id, model, variant, limits} <- @variants do
        entry = Offering.entry("char-" <> id, model, variant, id == "tts-rt-v2", limits)
        %{entry | upstream: "alternate/" <> id}
      end

    Offering.direct(:tts, :letters, __MODULE__, entries)
  end

  def stream,
    do:
      ContextTTSProvider.stream(__MODULE__, :character,
        socket: Vxpipe.CallEngine.LiveContextTTSSocket
      )

  def speech_protocol,
    do:
      Synthesis.context_protocol(__MODULE__, {:letter_stream, 1},
        sample_rates: [8_000, 16_000, 24_000, 48_000],
        language_source: :parameter,
        named_only: false,
        voice_catalog: __MODULE__
      )

  def filters, do: []
  def list(scope, query, _, _), do: Query.page([voice(scope)], query)
  def get(scope, id, _, _), do: {:ok, Enum.find([voice(scope)], &(&1.id == id))}

  defp voice(%{model: id}) do
    {:ok, offer} = offering(model: id)
    %{id: offer.rules.voice_default, name: "Reader", attributes: []}
  end

  defp offering(options), do: Offering.for_options(__MODULE__, options, "char-tts-rt-v2")

  def new(options) do
    {key, public} = Keyword.pop!(options, :api_key)

    with {:ok, descriptor} <- configure(public),
         do: {:ok, struct!(__MODULE__, Map.put(descriptor.settings, :api_key, key))}
  end

  def settings(config) do
    {:ok, offer} = offering(model: config.model)

    if offer.rules.language_required?,
      do: Synthesis.required_voice_settings(config),
      else: Synthesis.voice_settings(config)
  end

  @impl TTSProvider
  def models, do: Offering.models(__MODULE__)
  @impl TTSProvider
  def configure(options) do
    with {:ok, offer} <- offering(options), do: Synthesis.configure(offer, options)
  end

  @impl TTSProvider
  def start_link(options), do: ContextTTSSession.start_link(options, __MODULE__)
  @impl TTSProvider
  defdelegate speak(pid, reference, text), to: ContextTTSSession
  @impl TTSProvider
  defdelegate cancel(pid, reference, playback), to: ContextTTSSession
  @impl TTSProvider
  defdelegate close(pid), to: ContextTTSSession

  @impl ContextTTSProvider
  def request_configuration(config), do: ContextTTSProvider.configuration(__MODULE__, config)
  @impl ContextTTSProvider
  def connection_options(config) do
    [{_, endpoint}] = Registry.lookup(RoomRegistry, {__MODULE__, config.model})

    %{
      url: endpoint,
      headers: [
        {"authorization", "Letters " <> config.api_key},
        {"model", Offering.upstream(__MODULE__, config.model)}
      ]
    }
  end

  @impl ContextTTSProvider
  def new_context_id, do: {:ok, Integer.to_string(System.unique_integer([:positive]))}
  @impl ContextTTSProvider
  def open_utterance(config, id, text),
    do: [JSON.encode!(%{id: id, say: text, voice: config.voice, locale: config.language})]

  @impl ContextTTSProvider
  def close_utterance(_, id), do: JSON.encode!(%{finish: id})
  @impl ContextTTSProvider
  def cancel_utterance(_, id), do: JSON.encode!(%{cancel: id})
  @impl ContextTTSProvider
  def keepalive_payload(_, _), do: nil
  @impl ContextTTSProvider
  def close_socket(_), do: nil
  @impl ContextTTSProvider
  def validate_text(<<_>>), do: :ok
  def validate_text(_), do: {:error, :invalid_text}

  @impl ContextTTSProvider
  def decode_frame(payload) do
    case JSON.decode(payload) do
      {:ok, %{"id" => id, "letter" => letter, "pcm" => pcm}} ->
        {:ok, {:timed, {:audio_final, id, Base.decode64!(pcm)}, {:character, [{letter, 0, 1}]}}}

      {:ok, %{"cancelled" => id}} ->
        {:ok, {:final, id}}

      _ ->
        {:error, :invalid_message}
    end
  end

  @impl ContextTTSProvider
  def validate_audio(<<_, _>> = bytes), do: {:audio, bytes}
  def validate_audio(_), do: {:error, :invalid_audio}
end
