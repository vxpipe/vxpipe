defmodule Vxpipe.Providers.Google.TTS do
  @moduledoc false
  alias Vxpipe.CallEngine.Speech.{Models.GeminiTTS, Offering, Synthesis}
  alias Vxpipe.CallEngine.VoiceCatalog.NamedVoices
  alias Vxpipe.Providers.Google.{TTSRequest, TTSSession}

  alias Vxpipe.CallEngine.Speech.ModelLanguages

  @endpoint "https://generativelanguage.googleapis.com/v1beta/interactions"
  @default "gemini-3.8-flash-tts"

  @enforce_keys [:api_key, :model, :voice, :sample_rate]
  @derive {Inspect, only: [:model, :voice, :sample_rate]}
  defstruct @enforce_keys ++ [speech_ref: nil, endpoint: @endpoint, language: nil]

  def offerings,
    do:
      Offering.direct(:tts, :google, __MODULE__, [
        entry("gemini-3.8-flash-tts", :flash_3_8),
        entry("gemini-3.8-flash-lite-tts", :flash_lite_3_8),
        entry("gemini-3.1-flash-tts-preview", :flash_3_1_preview)
      ])

  defp entry(id, variant), do: Offering.entry(id, GeminiTTS, variant, recommended?(id))

  @doc false
  def recommended?(id), do: id == @default

  def speech_protocol,
    do:
      Synthesis.request_protocol(TTSSession, TTSRequest, {:google_tts, 1},
        sample_rates: [24_000],
        language_source: :parameter,
        named_only: false,
        voice_catalog: NamedVoices
      )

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
    with {:ok, offer} <- offering(options), do: Synthesis.validate(offer, options)
  end

  def settings(%{language: language} = config),
    do: ModelLanguages.option(language) ++ [model: config.model, voice: config.voice]

  def settings(config), do: [model: config.model, voice: config.voice]

  defdelegate validate_text(text), to: GeminiTTS

  def request_body(%__MODULE__{} = config, text) do
    %{
      model: Offering.upstream(__MODULE__, config.model),
      input: text,
      response_format: %{type: "audio"},
      generation_config: %{
        speech_config: [ModelLanguages.put(%{voice: config.voice}, :language, config.language)]
      },
      stream: true
    }
  end

  def request_options(%__MODULE__{} = config, text, into) do
    [
      headers: [
        {"x-goog-api-key", config.api_key},
        {"Api-Revision", "2026-05-20"},
        {"accept", "text/event-stream"}
      ],
      json: request_body(config, text),
      into: into,
      receive_timeout: 60_000,
      retry: false,
      max_redirects: 0,
      decode_body: false
    ]
  end
end
