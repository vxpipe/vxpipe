defmodule Vxpipe.Providers.AssemblyAI.TTS do
  @moduledoc false
  alias Vxpipe.CallEngine.Speech.{ModelLanguages, Models.AssemblyAITTS, Offering, Synthesis}
  alias Vxpipe.Providers.AssemblyAI.{Connection, TTSSession, Voices}

  @model "assemblyai-tts-1"
  @languages %{
    "en" => "english",
    "es" => "spanish",
    "de" => "german",
    "it" => "italian",
    "pt" => "portuguese",
    "fr" => "french"
  }
  @derive {Inspect, only: [:model, :sample_rate]}
  defstruct [:api_key, :endpoint, :model, :voice, :sample_rate, :language, :speech_ref]

  def offerings,
    do:
      Offering.direct(:tts, :assemblyai, __MODULE__, [
        Offering.entry(@model, AssemblyAITTS, :v1, true)
      ])

  def speech_protocol,
    do:
      Synthesis.context_protocol(TTSSession, {:assemblyai_tts, 1},
        auth: :optional_region,
        sample_rates: [16_000, 24_000],
        language_source: :parameter,
        named_only: false,
        voice_catalog: Voices
      )

  def models, do: Offering.models(__MODULE__)
  def offering(options), do: Offering.for_options(__MODULE__, options, @model)
  def new(options), do: Connection.new(__MODULE__, :tts, options)

  def public_options(options) do
    with {:ok, offer} <- offering(options), do: public_options(offer, options)
  end

  # The published descriptor and its opening-audio cache key include nil.
  def public_options(offer, options) do
    with {:ok, public} <- Synthesis.validate(offer, options),
         do: {:ok, Map.put_new(public, :language, nil)}
  end

  defdelegate settings(config), to: Synthesis, as: :voice_settings

  def connection_options(config) do
    query = %{
      model_id: Offering.upstream(__MODULE__, config.model),
      voice_id: config.voice,
      sample_rate: config.sample_rate,
      word_boundaries: true,
      encoding: "pcm_s16le"
    }

    Connection.websocket(
      config.endpoint,
      ModelLanguages.put(query, :language, @languages[config.language]),
      config.api_key
    )
    |> Map.merge(%{sample_rate: config.sample_rate, model: query.model_id})
  end

  defdelegate validate_text(text), to: AssemblyAITTS
end
