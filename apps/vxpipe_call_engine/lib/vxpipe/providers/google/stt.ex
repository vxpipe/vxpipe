defmodule Vxpipe.Providers.Google.STT do
  @moduledoc false

  @endpoint "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
  @maximum_message_bytes 262_144
  @maximum_audio_bytes 32_000
  @maximum_text_bytes 65_536

  @enforce_keys [:api_key, :model, :encoding, :sample_rate]
  @derive {Inspect, only: [:model, :encoding, :sample_rate]}
  defstruct @enforce_keys ++ [speech_ref: nil, endpoint: @endpoint, languages: []]

  alias Vxpipe.CallEngine.Speech.{Models, Offering, Recognition}
  alias Vxpipe.Providers.Google

  @default "gemini-3.5-transcribe-live"

  def offerings,
    do:
      Offering.direct(:stt, :google, __MODULE__, [
        %{
          Offering.entry(@default, Models.GeminiTranscribe, :live_3_5, true)
          | upstream: "models/" <> @default
        }
      ])

  def speech_protocol,
    do: %{
      capability: :stt,
      session: Google.STTSession,
      auth: :api_key,
      transport: {:wire, Google.STTSocket},
      input: Models.GeminiTranscribe,
      controls: [:force_end_turn],
      max_hints: :all,
      vad: true,
      boundary: :forced,
      provenance: :provider_reported,
      readiness: :provider_acknowledged,
      endpointing: :provider_semantic
    }

  def models, do: Offering.models(__MODULE__)
  def offering(options), do: Offering.for_options(__MODULE__, options, @default)

  def new(options) when is_list(options) do
    with true <- Offering.keywords?(options),
         {:ok, public} <- public_options(Keyword.drop(options, [:api_key])),
         api_key when is_binary(api_key) <- Keyword.get(options, :api_key),
         true <- byte_size(api_key) in 1..8_192,
         true <- Regex.match?(~r/\A[\x21-\x7E]+\z/, api_key) do
      {:ok, struct(__MODULE__, Map.put(public, :api_key, api_key))}
    else
      _invalid -> {:error, :invalid_configuration}
    end
  end

  def new(_options), do: {:error, :invalid_configuration}

  def public_options(options) do
    with {:ok, offer} <- offering(options), do: Recognition.validate(offer, options)
  end

  def settings(config) do
    base = [model: config.model, encoding: config.encoding, sample_rate: config.sample_rate]

    case Map.get(config, :languages, []) do
      [] -> base
      codes -> [languages: codes] ++ base
    end
  end

  def connection_options(%__MODULE__{} = config),
    do: %{url: config.endpoint, headers: [{"x-goog-api-key", config.api_key}]}

  def setup(%__MODULE__{} = config) do
    {:ok, offer} = offering(model: config.model)

    %{
      "setup" => %{
        "model" => offer.upstream,
        "generationConfig" => %{"responseModalities" => ["TEXT"]},
        "inputAudioTranscription" =>
          if(config.languages == [], do: %{}, else: %{"languageCodes" => config.languages})
      }
    }
  end

  def encode_audio(audio)
      when is_binary(audio) and byte_size(audio) > 0 and
             byte_size(audio) <= @maximum_audio_bytes and rem(byte_size(audio), 2) == 0 do
    {:ok,
     JSON.encode!(%{
       "realtimeInput" => %{
         "audio" => %{"data" => Base.encode64(audio), "mimeType" => "audio/pcm;rate=16000"}
       }
     })}
  end

  def encode_audio(_audio), do: {:error, :invalid_audio}

  def audio_stream_end, do: JSON.encode!(%{"realtimeInput" => %{"audioStreamEnd" => true}})

  def decode(payload) when is_binary(payload) and byte_size(payload) <= @maximum_message_bytes do
    case JSON.decode(payload) do
      {:ok, %{"error" => _error}} -> {:error, :provider_failure}
      {:ok, message} when is_map(message) -> decode_message(message)
      _invalid -> {:error, :invalid_message}
    end
  end

  def decode(_payload), do: {:error, :invalid_message}

  defp decode_message(%{"setupComplete" => setup}) when not is_map(setup),
    do: {:error, :invalid_message}

  defp decode_message(message) do
    with {:ok, activity} <- activity(message),
         {:ok, content} <- content(message) do
      events =
        []
        |> append(Map.has_key?(message, "setupComplete"), :ready)
        |> append(activity != nil, activity)
        |> Kernel.++(content)
        |> append(Map.has_key?(message, "goAway"), :go_away)

      {:ok, events}
    end
  end

  defp append(events, true, value), do: events ++ [value]
  defp append(events, false, _value), do: events

  defp activity(%{"voiceActivity" => %{"type" => "ACTIVITY_START"}}),
    do: {:ok, :activity_start}

  defp activity(%{"voiceActivity" => %{"type" => "ACTIVITY_END"}}),
    do: {:ok, :activity_end}

  defp activity(%{"voiceActivity" => _activity}), do: {:error, :invalid_message}
  defp activity(_message), do: {:ok, nil}

  defp content(%{"serverContent" => content}) when is_map(content) do
    with {:ok, interim} <- transcription(content, "interimInputTranscription", :interim),
         {:ok, final} <- transcription(content, "inputTranscription", :final) do
      {:ok, interim ++ final}
    end
  end

  defp content(%{"serverContent" => _content}), do: {:error, :invalid_message}
  defp content(_message), do: {:ok, []}

  defp transcription(content, key, kind) do
    case Map.fetch(content, key) do
      :error ->
        {:ok, []}

      {:ok, %{"text" => text}}
      when is_binary(text) and byte_size(text) <= @maximum_text_bytes ->
        if String.valid?(text), do: {:ok, [{kind, text}]}, else: {:error, :invalid_message}

      _invalid ->
        {:error, :invalid_message}
    end
  end
end
