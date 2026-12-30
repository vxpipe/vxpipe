defmodule Vxpipe.Providers.ElevenLabs.TTS do
  @moduledoc false
  alias Vxpipe.CallEngine.Speech.{Models.ElevenTTS, Offering, Synthesis, TimingSpans}
  alias Vxpipe.Providers.ElevenLabs.{TTSSession, Voices}

  @endpoint "https://api.elevenlabs.io/v1/text-to-speech"
  @rates [8_000, 16_000, 24_000, 48_000]
  @enforce_keys [:api_key, :model, :voice, :sample_rate]
  @derive {Inspect, only: [:model, :voice, :sample_rate]}
  defstruct @enforce_keys ++ [:speech_ref, endpoint: @endpoint, language: nil]

  @default "eleven_flash_v2_5"

  def offerings do
    Offering.direct(:tts, :elevenlabs, __MODULE__, [
      Offering.entry(@default, ElevenTTS, :flash_v2_5, true),
      Offering.entry("eleven_multilingual_v2", ElevenTTS, :multilingual_v2, false)
    ])
  end

  def speech_protocol,
    do:
      Synthesis.context_protocol(TTSSession, {:elevenlabs_tts, 1},
        sample_rates: @rates,
        language_source: :parameter,
        named_only: false,
        voice_catalog: Voices
      )

  def models, do: Offering.models(__MODULE__)
  def offering(options), do: Offering.for_options(__MODULE__, options, @default)

  def new(options) when is_list(options) do
    with true <- Offering.keywords?(options),
         {:ok, public} <- public_options(Keyword.drop(options, [:api_key])),
         key <- Keyword.get(options, :api_key),
         :ok <- Vxpipe.Providers.APIKeyCredential.validate("api_key", %{"api_key" => key}) do
      {:ok, struct(__MODULE__, Map.put(public, :api_key, key))}
    else
      _invalid -> {:error, :invalid_configuration}
    end
  end

  def new(_options), do: {:error, :invalid_configuration}

  def public_options(options) do
    with {:ok, offer} <- offering(options), do: Synthesis.validate(offer, options)
  end

  defdelegate settings(config), to: Synthesis, as: :voice_settings
  defdelegate validate_text(text), to: ElevenTTS

  def websocket_models, do: Enum.map(models(), & &1.id)
  def websocket_compatible?(model), do: model in websocket_models()

  def connection_options(%__MODULE__{} = config) do
    uri = URI.new!(config.endpoint)
    scheme = if uri.scheme == "https", do: "wss", else: "ws"
    path = String.trim_trailing(uri.path || "", "/") <> "/#{config.voice}/multi-stream-input"

    url =
      %{uri | scheme: scheme, path: path, userinfo: nil, fragment: nil, query: query(config)}
      |> URI.to_string()

    %{url: url, headers: [{"xi-api-key", config.api_key}]}
  end

  def new_context_id,
    do: {:ok, "ctx_" <> Base.encode16(:crypto.strong_rand_bytes(9), case: :lower)}

  def open_utterance(%__MODULE__{}, context, text)
      when is_binary(context) and is_binary(text) do
    [
      JSON.encode!(%{"text" => " ", "context_id" => context}),
      JSON.encode!(%{"text" => text, "context_id" => context}),
      JSON.encode!(%{"context_id" => context, "flush" => true}),
      JSON.encode!(%{"context_id" => context, "close_context" => true})
    ]
  end

  def close_utterance(%__MODULE__{}, context) when is_binary(context),
    do: JSON.encode!(%{"context_id" => context, "close_context" => true})

  def close_socket(%__MODULE__{}), do: JSON.encode!(%{"close_socket" => true})

  def keepalive_payload(%__MODULE__{}, context) when is_binary(context),
    do: JSON.encode!(%{"text" => "", "context_id" => context})

  def decode_frame(payload) when is_binary(payload) and byte_size(payload) <= 2_097_152 do
    case JSON.decode(payload) do
      {:ok, %{"audio" => encoded, "contextId" => context} = frame}
      when is_binary(encoded) and is_binary(context) ->
        with {:ok, pcm} <- Base.decode64(encoded),
             {:audio, pcm} <- validate_audio(pcm) do
          kind = if frame["isFinal"] == true, do: :audio_final, else: :audio
          alignment = timing(frame["alignment"]) || timing(frame["normalizedAlignment"])
          TimingSpans.audio({kind, context, pcm}, :chunk, alignment)
        else
          _invalid -> {:error, :invalid_message}
        end

      {:ok, %{"isFinal" => true, "contextId" => context}} when is_binary(context) ->
        {:ok, {:final, context}}

      _other ->
        {:error, :invalid_message}
    end
  end

  def decode_frame(_payload), do: {:error, :invalid_message}

  def validate_audio(audio) when is_binary(audio) do
    if byte_size(audio) > 0 and byte_size(audio) <= 1_048_576 and rem(byte_size(audio), 2) == 0,
      do: {:audio, audio},
      else: {:error, :invalid_message}
  end

  def validate_audio(_audio), do: {:error, :invalid_message}

  defp timing(%{} = data) do
    TimingSpans.characters(
      data["chars"],
      data["charStartTimesMs"] || data["char_start_times_ms"],
      data["charDurationsMs"] || data["char_durations_ms"]
    )
  end

  defp timing(_), do: nil

  defp query(config) do
    URI.encode_query(
      Map.merge(if(config.language, do: %{"language_code" => config.language}, else: %{}), %{
        "model_id" => Offering.upstream(__MODULE__, config.model),
        "output_format" => "pcm_#{config.sample_rate}",
        "sync_alignment" => "true",
        "inactivity_timeout" => "180"
      })
    )
  end
end
