defmodule Vxpipe.Providers.Mistral.TTS do
  @moduledoc false
  alias Vxpipe.CallEngine.Speech.{Models.VoxtralTTS, Offering, Synthesis}
  alias Vxpipe.Providers.Mistral.{TTSSession, Voices}

  @model "voxtral-mini-tts-3-0"
  @enforce_keys [:api_key, :model, :voice, :sample_rate]
  @derive {Inspect, only: [:model, :voice, :sample_rate]}
  defstruct @enforce_keys ++
              [speech_ref: nil, endpoint: "wss://api.mistral.ai/v1/audio/speech/realtime"]

  def offerings,
    do:
      Offering.direct(:tts, :mistral, __MODULE__, [
        Offering.entry(@model, VoxtralTTS, :mini_3, true)
      ])

  def speech_protocol,
    do:
      Synthesis.context_protocol(TTSSession, {:mistral_tts, 1},
        sample_rates: [24_000],
        language_source: :input_text,
        named_only: false,
        voice_catalog: Voices
      )

  def models, do: Offering.models(__MODULE__)
  def offering(options), do: Offering.for_options(__MODULE__, options, @model)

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

  def connection_options(config),
    do: %{
      url:
        config.endpoint <>
          "?" <> URI.encode_query(model: Offering.upstream(__MODULE__, config.model)),
      headers: [{"authorization", "Bearer " <> config.api_key}],
      voice: config.voice
    }

  def new_context_id, do: {:ok, Base.encode16(:crypto.strong_rand_bytes(12))}

  def open_utterance(_config, context, text),
    do: [
      {:append, context, JSON.encode!(%{type: "input_text.append", text: text})},
      ~s({"type":"input_text.flush"})
    ]

  def close_utterance(_config, _context), do: ~s({"type":"input_text.flush"})
  def close_socket(_config), do: ~s({"type":"input_text.end"})
  def keepalive_payload(_config, _context), do: nil

  def validate_audio(audio)
      when is_binary(audio) and byte_size(audio) in 2..1_048_576 and rem(byte_size(audio), 2) == 0,
      do: {:audio, audio}

  def validate_audio(_), do: {:error, :invalid_audio}

  defdelegate validate_text(text), to: VoxtralTTS
end
