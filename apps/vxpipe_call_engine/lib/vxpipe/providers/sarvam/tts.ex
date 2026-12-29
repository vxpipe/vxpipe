defmodule Vxpipe.Providers.Sarvam.TTS do
  @moduledoc false
  alias Vxpipe.CallEngine.Speech.{Models.Bulbul, Offering, Synthesis}
  alias Vxpipe.Providers.Sarvam.{TTSRequest, TTSSession, Voices}
  @model "bulbul:v4-flash"

  @endpoint "wss://api.sarvam.ai/text-to-speech/ws"
  @enforce_keys [:api_key, :model, :voice, :sample_rate]
  @derive {Inspect, only: [:model, :voice, :sample_rate]}
  defstruct @enforce_keys ++ [speech_ref: nil, language: "en-IN", endpoint: @endpoint]

  def offerings,
    do:
      Offering.direct(:tts, :sarvam, __MODULE__, [
        Offering.entry(@model, Bulbul, :flash_v4, true)
      ])

  def speech_protocol,
    do:
      Synthesis.request_protocol(TTSSession, TTSRequest, {:sarvam_tts, 1},
        sample_rates: [16_000, 24_000],
        language_source: :parameter,
        named_only: true,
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

  defdelegate settings(config), to: Synthesis, as: :required_voice_settings
  defdelegate validate_text(text), to: Bulbul

  def connection_options(config) do
    query =
      URI.encode_query(%{
        model: Offering.upstream(__MODULE__, config.model),
        send_completion_event: true
      })

    %{url: config.endpoint <> "?" <> query, headers: [{"api-subscription-key", config.api_key}]}
  end

  def frames(config, text) do
    language = if config.language == "or-IN", do: "od-IN", else: config.language

    first = %{
      type: "config",
      data: %{
        language_code: language,
        speaker: config.voice,
        output_audio_codec: "linear16",
        speech_sample_rate: Integer.to_string(config.sample_rate)
      }
    }

    chunks =
      text
      |> String.codepoints()
      |> Enum.chunk_every(2500)
      |> Enum.map(&%{type: "text", data: %{text: Enum.join(&1)}})

    [first | chunks] ++ [%{type: "flush"}]
  end
end
