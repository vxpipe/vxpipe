defmodule Vxpipe.Providers.MiniMax.TTS do
  @moduledoc false
  alias Vxpipe.CallEngine.Speech.{Models.MiniMaxSpeech, Offering, Synthesis}
  alias Vxpipe.Providers.MiniMax.{TTSRequest, TTSSession, Voices}
  alias Vxpipe.Providers.MiniMax

  @model "speech-2.8-turbo"
  @enforce_keys [:api_key, :endpoint, :model, :voice, :sample_rate]
  @derive {Inspect, only: [:model, :voice, :sample_rate]}
  defstruct @enforce_keys ++ [speech_ref: nil, language: nil]

  @boost %{
    "af" => "Afrikaans",
    "ar" => "Arabic",
    "bg" => "Bulgarian",
    "ca" => "Catalan",
    "cmn" => "Chinese",
    "cs" => "Czech",
    "da" => "Danish",
    "de" => "German",
    "el" => "Greek",
    "en" => "English",
    "es" => "Spanish",
    "fa" => "Persian",
    "fi" => "Finnish",
    "fil" => "Filipino",
    "fr" => "French",
    "he" => "Hebrew",
    "hi" => "Hindi",
    "hr" => "Croatian",
    "hu" => "Hungarian",
    "id" => "Indonesian",
    "it" => "Italian",
    "ja" => "Japanese",
    "ko" => "Korean",
    "ms" => "Malay",
    "nl" => "Dutch",
    "nn" => "Nynorsk",
    "no" => "Norwegian",
    "pl" => "Polish",
    "pt" => "Portuguese",
    "ro" => "Romanian",
    "ru" => "Russian",
    "sk" => "Slovak",
    "sl" => "Slovenian",
    "sv" => "Swedish",
    "ta" => "Tamil",
    "th" => "Thai",
    "tr" => "Turkish",
    "uk" => "Ukrainian",
    "vi" => "Vietnamese",
    "yue" => "Chinese,Yue",
    "zh" => "Chinese"
  }

  def start_message(config),
    do: %{
      subtitle_enable: true,
      subtitle_type: "word_streaming",
      event: "task_start",
      model: Offering.upstream(__MODULE__, config.model),
      language_boost: Map.get(@boost, config.language, "auto"),
      voice_setting: %{voice_id: config.voice},
      audio_setting: %{format: "pcm", sample_rate: config.sample_rate, channel: 1}
    }

  def offerings,
    do:
      Offering.direct(:tts, :minimax, __MODULE__, [
        Offering.entry(@model, MiniMaxSpeech, :turbo_2_8, true)
      ])

  def speech_protocol,
    do:
      Synthesis.request_protocol(TTSSession, TTSRequest, {:minimax_tts, 1},
        sample_rates: [16_000, 24_000],
        language_source: :parameter,
        named_only: false,
        auth: :optional_region,
        timing: :word,
        voice_catalog: Voices
      )

  def models, do: Offering.models(__MODULE__)
  def offering(options), do: Offering.for_options(__MODULE__, options, @model)

  def new(options) when is_list(options) do
    with true <- Offering.keywords?(options),
         {:ok, public} <- public_options(Keyword.drop(options, [:api_key, :region])),
         key <- Keyword.get(options, :api_key),
         :ok <- Vxpipe.Providers.APIKeyCredential.validate("api_key", %{"api_key" => key}),
         {:ok, endpoints} <-
           MiniMax.endpoints(Keyword.get(options, :region, MiniMax.default_region())) do
      {:ok, struct!(__MODULE__, Map.merge(public, %{api_key: key, endpoint: endpoints.tts}))}
    else
      _invalid -> {:error, :invalid_configuration}
    end
  end

  def new(_options), do: {:error, :invalid_configuration}

  def public_options(options) do
    with {:ok, offer} <- offering(options), do: Synthesis.validate(offer, options)
  end

  defdelegate settings(config), to: Synthesis, as: :voice_settings
  defdelegate validate_text(text), to: MiniMaxSpeech
end
