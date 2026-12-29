defmodule Vxpipe.Providers.Zenmux.TTS do
  @moduledoc false
  alias Vxpipe.CallEngine.Speech.{Models.GeminiTTS, Offering, Synthesis}
  alias Vxpipe.CallEngine.VoiceCatalog.NamedVoices
  alias Vxpipe.Providers.Zenmux.{TTSRequest, TTSSession}

  alias Vxpipe.Providers.Zenmux.Credential

  @model "google/gemini-3.1-flash-tts-preview"
  @derive {Inspect, only: [:model, :voice, :sample_rate]}
  @enforce_keys [:api_key, :model, :voice, :sample_rate]
  defstruct @enforce_keys ++ [speech_ref: nil, endpoint: "https://zenmux.ai/api/v1/audio/speech"]

  def offerings,
    do:
      Offering.direct(:tts, :zenmux, __MODULE__, [
        Offering.entry(@model, GeminiTTS, :flash_3_1_preview, true,
          languages: [],
          language_default: "input_text",
          named_only: true
        )
      ])

  def speech_protocol,
    do:
      Synthesis.request_protocol(TTSSession, TTSRequest, {:zenmux_tts, 1},
        sample_rates: [24_000],
        language_source: :none,
        named_only: true,
        voice_catalog: NamedVoices
      )

  def models, do: Offering.models(__MODULE__)
  def offering(options), do: Offering.for_options(__MODULE__, options, @model)

  def new(options) when is_list(options) do
    with true <- Offering.keywords?(options),
         {key, options} <- Keyword.pop(options, :api_key),
         :ok <- Credential.validate("api_key", %{"api_key" => key}),
         {:ok, public} <- public_options(options) do
      {:ok, struct!(__MODULE__, Map.put(public, :api_key, key))}
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  def new(_), do: {:error, :invalid_configuration}

  def public_options(options) do
    with {:ok, offer} <- offering(options), do: Synthesis.validate(offer, options)
  end

  def settings(config), do: [model: config.model, voice: config.voice]

  defdelegate validate_text(text), to: GeminiTTS

  def request_body(%__MODULE__{} = config, text),
    do: %{
      model: Offering.upstream(__MODULE__, config.model),
      input: text,
      voice: config.voice,
      response_format: "pcm",
      stream: true
    }
end
