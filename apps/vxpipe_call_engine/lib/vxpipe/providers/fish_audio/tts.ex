defmodule Vxpipe.Providers.FishAudio.TTS do
  @moduledoc false
  alias Vxpipe.CallEngine.Speech.{ModelLanguages, Models.FishS2, Offering, Synthesis}
  alias Vxpipe.Providers.FishAudio.{TTSRequest, TTSSession, Voices}
  @model "s2.1-pro"

  @endpoint "wss://api.fish.audio/v1/tts/live"
  @enforce_keys [:api_key, :model, :voice, :sample_rate]
  @derive {Inspect, only: [:model, :voice, :sample_rate]}
  defstruct @enforce_keys ++ [speech_ref: nil, endpoint: @endpoint, language: nil]

  def offerings,
    do:
      Offering.direct(:tts, :fish_audio, __MODULE__, [
        Offering.entry(@model, FishS2, :pro_2_1, true)
      ])

  def speech_protocol,
    do:
      Synthesis.request_protocol(TTSSession, TTSRequest, {:fish_audio_tts, 1},
        sample_rates: [16_000, 24_000],
        language_source: :parameter,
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
  defdelegate validate_text(text), to: FishS2

  def messages(config, text) do
    request = %{
      text: "",
      reference_id: config.voice,
      format: "pcm",
      sample_rate: config.sample_rate
    }

    chunks =
      text
      |> String.graphemes()
      |> Enum.chunk_every(256)
      |> Enum.map(&%{event: "text", text: Enum.join(&1)})

    [%{event: "start", request: ModelLanguages.put(request, :language, config.language)} | chunks] ++
      [%{event: "flush"}]
  end
end
