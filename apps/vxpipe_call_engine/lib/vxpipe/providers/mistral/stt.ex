defmodule Vxpipe.Providers.Mistral.STT do
  @moduledoc false
  @endpoint "wss://api.mistral.ai/v1/audio/transcriptions/realtime"
  @enforce_keys [:api_key, :model, :encoding, :sample_rate]
  @derive {Inspect, only: [:model, :encoding, :sample_rate]}
  defstruct @enforce_keys ++ [speech_ref: nil, endpoint: @endpoint, language: nil]

  alias Vxpipe.CallEngine.Speech.{Models, Offering, Recognition}
  alias Vxpipe.Providers.Mistral

  @default "voxtral-mini-transcribe-realtime-3-1"
  @previous "voxtral-mini-transcribe-realtime-3-0"

  def offerings,
    do:
      Offering.direct(:stt, :mistral, __MODULE__, [
        Offering.entry(@default, Models.VoxtralTranscribe, :mini_3_1, true),
        Offering.entry(@previous, Models.VoxtralTranscribe, :mini_3, false)
      ])

  def speech_protocol,
    do: %{
      capability: :stt,
      session: Mistral.STTSession,
      auth: :api_key,
      transport: {:wire, Mistral.STTSocket},
      input: Models.VoxtralTranscribe,
      streaming_agent_models: [@default, @previous],
      agent_streams: %{@default => Mistral.AgentStream},
      controls: [:finite_input, :eager_end, :resume],
      max_hints: 1,
      vad: true,
      boundary:
        {:direct, :mistral, __MODULE__,
         [
           {@default, @default, Models.VoxtralTranscribe, :mini_3_1},
           {@previous, @previous, Models.VoxtralTranscribe, :mini_3}
         ]},
      # Allow 3 s of provider endpointing plus the 480 ms transcription delay.
      final_wait_ms: 4_000,
      provenance: :locally_measured,
      readiness: :provider_acknowledged,
      endpointing: :provider_semantic
    }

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
    with {:ok, offer} <- offering(options), do: Recognition.validate(offer, options)
  end

  def settings(config),
    do: [
      language: config.language,
      model: config.model,
      encoding: config.encoding,
      sample_rate: config.sample_rate
    ]

  def connection_options(%__MODULE__{} = config) do
    {:ok, offer} = offering(model: config.model)

    %{
      url: config.endpoint <> "?" <> URI.encode_query(model: offer.upstream),
      headers: [{"authorization", "Bearer " <> config.api_key}]
    }
  end

  def session_settings(config) do
    %{
      "audio_format" => %{"encoding" => "pcm_s16le", "sample_rate" => 16_000},
      "turn_detection" => %{},
      "target_streaming_delay_ms" => 480
    }
    |> Vxpipe.CallEngine.Speech.ModelLanguages.put("language", config.language)
  end

  def acknowledged?(config, %{"turn_detection" => detection} = settings) when is_map(detection) do
    expected = session_settings(config)

    Enum.all?(Map.delete(expected, "turn_detection"), fn {k, v} -> settings[k] == v end) and
      settings["language"] == config.language
  end

  def acknowledged?(_, _), do: false

  def validate_audio(audio)
      when is_binary(audio) and byte_size(audio) in 1..32_000 and rem(byte_size(audio), 2) == 0,
      do: :ok

  def validate_audio(_audio), do: {:error, :invalid_audio}
end
