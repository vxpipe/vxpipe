defmodule Vxpipe.Providers.Deepgram.FluxTextToSpeech do
  @moduledoc false

  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.Speech.{Models.FluxTTS, Offering, Synthesis}
  alias Vxpipe.CallEngine.VoiceCatalog.NamedVoices
  alias Vxpipe.Providers.Deepgram.TTSSession
  alias Vxpipe.Providers.Deepgram.FluxTextToSpeech.Signal

  @endpoint "wss://api.deepgram.com/v2/speak"
  @maximum_audio_bytes 1_048_576
  @maximum_code_bytes 128
  @maximum_identifier_bytes 128
  @maximum_message_bytes 262_144
  @maximum_text_bytes 65_536
  @default_wire "flux-haley-en"

  @derive {Inspect, only: [:model, :encoding, :sample_rate]}
  @enforce_keys [:api_key, :model, :encoding, :sample_rate]
  defstruct @enforce_keys ++ [endpoint: @endpoint, speech_ref: nil]

  @type t :: %__MODULE__{
          api_key: String.t(),
          endpoint: String.t(),
          model: String.t(),
          encoding: :linear16,
          sample_rate: pos_integer()
        }

  def offerings,
    do:
      Offering.direct(:tts, :deepgram, __MODULE__, [
        Offering.entry("flux", FluxTTS, :english, true)
      ])

  def speech_protocol,
    do:
      Synthesis.persistent_protocol(TTSSession, {:deepgram_flux_tts, 1},
        sample_rates: [8_000, 16_000, 24_000, 32_000, 44_100, 48_000],
        language_source: :voice,
        named_only: false,
        voice_catalog: NamedVoices
      )

  def models, do: Offering.models(__MODULE__)

  def model_for_voice(voice) do
    with {:ok, [offer]} <- offerings(), do: model_for_voice(offer, voice)
  end

  defp model_for_voice(offer, voice) do
    if offer.model.valid_voice?(offer.variant, voice),
      do: {:ok, offer.upstream <> "-" <> voice <> "-en"},
      else: {:error, :unsupported_capability}
  end

  def wire_model?(offer, id) do
    is_binary(id) and String.starts_with?(id, offer.upstream <> "-") and
      (byte_size(id) - byte_size(offer.upstream) - 1) in 1..120 and
      (not offer.rules.named_only or
         Enum.any?(offer.rules.voice_names, &(model_for_voice(offer, &1) == {:ok, id})))
  end

  # Released Flows can pin the complete wire name with an explicit encoding.
  # A family selection instead supplies a voice and defaults to linear PCM.
  def selection_options(offer, selection) do
    family? = selection.model == offer.id
    fields = if family?, do: [:voice, :encoding, :sample_rate], else: [:encoding, :sample_rate]
    languages = CapabilitySelection.languages(selection)
    default = if family?, do: "linear16"

    with true <-
           languages == [] or (family? and languages == ["en"] and "en" in offer.rules.languages),
         {:ok, options} <- Offering.normalize(selection.options, fields),
         {"linear16", options} <- Keyword.pop(options, :encoding, default),
         {:ok, public} <- public_options(offer, [model: selection.model] ++ options) do
      {:ok, [model: public.model, encoding: :linear16] ++ Keyword.take(options, [:sample_rate])}
    else
      _ -> {:error, :unsupported_capability}
    end
  end

  def settings(config),
    do: [model: config.model, encoding: config.encoding, sample_rate: config.sample_rate]

  def new(options) when is_list(options) do
    with true <- Offering.keywords?(options),
         true <- valid_api_key?(Keyword.get(options, :api_key)),
         {:ok, public} <- public_options(Keyword.delete(options, :api_key)) do
      {:ok, struct(__MODULE__, Map.put(public, :api_key, Keyword.fetch!(options, :api_key)))}
    else
      _invalid -> {:error, :invalid_configuration}
    end
  end

  def public_options(options) do
    with {:ok, [offer]} <- offerings(), do: public_options(offer, options)
  end

  def public_options(offer, options) do
    with true <- Offering.keywords?(options),
         {:linear16, options} <- Keyword.pop(options, :encoding, :linear16),
         {:ok, options} <-
           Keyword.validate(options,
             model: @default_wire,
             voice: nil,
             sample_rate: offer.rules.sample_rate
           ),
         rate = Keyword.fetch!(options, :sample_rate),
         true <- rate in offer.rules.sample_rates,
         {:ok, wire} <- wire_name(offer, options) do
      {:ok, %{model: wire, encoding: :linear16, sample_rate: rate}}
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  defp wire_name(offer, options) do
    model = Keyword.fetch!(options, :model)

    cond do
      model == offer.id ->
        with {:ok, public} <- Synthesis.validate(offer, options),
             do: model_for_voice(offer, public.voice)

      is_nil(options[:voice]) and wire_model?(offer, model) ->
        {:ok, model}

      true ->
        {:error, :invalid_configuration}
    end
  end

  def new!(options) do
    case new(options) do
      {:ok, provider} -> provider
      {:error, reason} -> raise ArgumentError, "invalid Flux TTS configuration: #{reason}"
    end
  end

  def connection_options(%__MODULE__{} = config) do
    query =
      URI.encode_query(%{
        "encoding" => "linear16",
        "model" => config.model,
        "sample_rate" => Integer.to_string(config.sample_rate)
      })

    %{
      url: config.endpoint <> "?" <> query,
      headers: [{"Authorization", "Token " <> config.api_key}]
    }
  end

  def encode_speak(text) when is_binary(text) and byte_size(text) <= @maximum_text_bytes do
    JSON.encode!(%{"type" => "Speak", "text" => text})
  end

  def encode_flush, do: JSON.encode!(%{"type" => "Flush"})

  def encode_interrupt(playback_offset_ms)
      when is_integer(playback_offset_ms) and playback_offset_ms >= 0 do
    JSON.encode!(%{
      "type" => "Interrupt",
      "playback_offset" => %{"type" => "time_ms", "value" => playback_offset_ms}
    })
  end

  def decode(payload) when is_binary(payload) do
    if byte_size(payload) > @maximum_message_bytes do
      {:error, :message_too_large}
    else
      case JSON.decode(payload) do
        {:ok, message} when is_map(message) -> decode_message(message)
        {:ok, _other} -> {:error, :invalid_message}
        {:error, _reason} -> {:error, :invalid_json}
      end
    end
  end

  def decode_audio(payload) when is_binary(payload) do
    cond do
      byte_size(payload) == 0 -> {:error, :empty_audio}
      byte_size(payload) > @maximum_audio_bytes -> {:error, :audio_too_large}
      true -> {:audio, payload}
    end
  end

  def maximum_audio_bytes, do: @maximum_audio_bytes
  def maximum_message_bytes, do: @maximum_message_bytes

  defp decode_message(%{"type" => "Connected", "request_id" => request_id}) do
    signal(:connected, request_id, nil, nil)
  end

  defp decode_message(%{"type" => "SpeechStarted", "speech_id" => speech_id} = message) do
    signal(:speech_started, Map.get(message, "request_id"), speech_id, nil)
  end

  defp decode_message(%{"type" => "Flushed", "speech_id" => speech_id} = message) do
    signal(:flushed, Map.get(message, "request_id"), speech_id, nil)
  end

  defp decode_message(%{"type" => "SpeechMetadata", "speech_id" => speech_id} = message) do
    signal(:speech_completed, Map.get(message, "request_id"), speech_id, nil)
  end

  defp decode_message(%{"type" => "SpeechInterrupted", "metadata" => metadata} = message)
       when is_map(metadata) do
    with {:ok, signal} <-
           signal(:speech_interrupted, message["request_id"], metadata["speech_id"], nil) do
      case message do
        %{"audio_played_ms" => ms, "text_spoken" => spoken, "text_remaining" => remaining}
        when is_integer(ms) and ms >= 0 and is_binary(spoken) and is_binary(remaining) ->
          {:ok, %{signal | audio_played_ms: ms, text_spoken: spoken, text_remaining: remaining}}

        _ ->
          {:ok, signal}
      end
    end
  end

  defp decode_message(%{"type" => "Warning", "code" => code} = message) do
    signal(:warning, Map.get(message, "request_id"), nil, code)
  end

  defp decode_message(%{"type" => "Error", "code" => code} = message) do
    signal(:failed, Map.get(message, "request_id"), nil, code)
  end

  defp decode_message(%{"type" => type})
       when type in [
              "Connected",
              "SpeechStarted",
              "Flushed",
              "SpeechMetadata",
              "SpeechInterrupted",
              "Warning",
              "Error"
            ],
       do: {:error, :invalid_message}

  defp decode_message(%{"type" => type})
       when type in ["SessionMetadata", "ConfigureSuccess", "ConfigureFailure"],
       do: {:ignore, :session_message}

  defp decode_message(%{"type" => _type}), do: {:ignore, :unknown_message}
  defp decode_message(_message), do: {:error, :invalid_message}

  defp signal(kind, request_id, speech_id, code) do
    if valid_optional_identifier?(request_id) and valid_optional_identifier?(speech_id) and
         valid_optional_code?(code) do
      {:ok,
       %Signal{
         kind: kind,
         request_id: request_id,
         provider_speech_id: speech_id,
         provider_code: code
       }}
    else
      {:error, :invalid_message}
    end
  end

  defp valid_api_key?(value), do: is_binary(value) and byte_size(String.trim(value)) > 0

  defp valid_identifier?(value) do
    is_binary(value) and byte_size(value) > 0 and byte_size(value) <= @maximum_identifier_bytes
  end

  defp valid_optional_identifier?(nil), do: true
  defp valid_optional_identifier?(value), do: valid_identifier?(value)

  defp valid_optional_code?(nil), do: true

  defp valid_optional_code?(value) do
    is_binary(value) and byte_size(value) > 0 and byte_size(value) <= @maximum_code_bytes
  end
end
