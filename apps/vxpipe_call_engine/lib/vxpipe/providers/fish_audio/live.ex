defmodule Vxpipe.Providers.FishAudio.Live do
  @moduledoc "Pure Live 3 configuration and Duplex Converse negotiation."
  alias Vxpipe.CallEngine.Speech.{Model, ModelLanguages}
  alias Vxpipe.Providers.APIKeyCredential
  alias Vxpipe.Providers.FishAudio.{Protocol, RealtimeConnection}

  @model "live-3"
  @voice "1c8ce946e6c847e6a3b32a88cce2a1e4"
  @endpoint "wss://api.fish.audio/v1/duplex/converse"
  @audio %{"encoding" => "pcm_s16le", "sample_rate" => 16_000, "output_sample_rate" => 24_000}
  @enforce_keys [:api_key, :model, :voice, :language]
  @derive {Inspect, only: [:model, :language]}
  defstruct @enforce_keys

  def models do
    [Model.new(@model, "Live 3", false, Model.free_voice(@voice)) |> Map.put(:requires_llm, true)]
  end

  def new(options) do
    with true <- Keyword.keyword?(options),
         [key] <- Keyword.get_values(options, :api_key),
         :ok <- APIKeyCredential.validate("api_key", %{"api_key" => key}),
         {:ok, public} <- public_options(Keyword.delete(options, :api_key)) do
      {:ok,
       %__MODULE__{model: @model, api_key: key, voice: public.voice, language: public.language}}
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  def public_options(options) do
    with true <- Keyword.keyword?(options),
         true <- length(options) == length(Enum.uniq(Keyword.keys(options))),
         {:ok, fields} <-
           Keyword.validate(options,
             model: @model,
             voice: @voice,
             language: "en",
             turn_control: "provider"
           ),
         @model <- fields[:model],
         "provider" <- fields[:turn_control],
         voice when is_binary(voice) <- fields[:voice],
         true <- Regex.match?(~r/\A[0-9a-f]{32}\z/, voice),
         true <- ModelLanguages.valid?(:sts, "fish_audio", @model, [fields[:language]]) do
      {:ok, Map.new(fields)}
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  def connection(%__MODULE__{} = config),
    do: %RealtimeConnection{
      url: @endpoint,
      headers: [{"authorization", "Bearer " <> config.api_key}]
    }

  def start(%__MODULE__{} = config) do
    Protocol.frame(%{
      type: "session.start",
      audio: @audio,
      language: config.language,
      voice: %{reference_id: config.voice},
      turns: %{
        eager: false,
        backchannel: false,
        interim: false,
        transcription: true,
        speech_started: true
      },
      playback: %{delay_ms: 100},
      session_ending: true
    })
  end

  def negotiate(%{
        "type" => "session.started",
        "audio" => @audio,
        "limits" => %{
          "max_session_s" => duration,
          "idle_s" => idle,
          "max_text_bytes" => text,
          "max_message_bytes" => message
        }
      })
      when is_integer(duration) and duration > 0 and is_integer(idle) and idle > 0 and
             is_integer(text) and text >= 4 and is_integer(message) and message >= 1024 do
    {:ok,
     %{
       duration: min(3600, duration),
       idle: min(60, idle),
       text: min(text, 4096),
       message: min(message, 131_072)
     }}
  end

  def negotiate(_), do: {:error, :configuration_not_acknowledged}
end
