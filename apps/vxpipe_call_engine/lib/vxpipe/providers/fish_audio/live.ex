defmodule Vxpipe.Providers.FishAudio.Live do
  @moduledoc "Pure Live 3 configuration and Duplex Converse negotiation."
  alias Vxpipe.CallEngine.Speech.{Offering, TwoWay}
  alias Vxpipe.Providers.APIKeyCredential
  alias Vxpipe.Providers.FishAudio.{LiveSession, Protocol, RealtimeConnection, STS, Voices}

  @endpoint "wss://api.fish.audio/v1/duplex/converse"
  @audio %{"encoding" => "pcm_s16le", "sample_rate" => 16_000, "output_sample_rate" => 24_000}
  @enforce_keys [:api_key, :model, :voice, :language]
  @derive {Inspect, only: [:model, :language]}
  defstruct @enforce_keys ++ [:speech_ref]

  def offerings, do: STS.offerings(__MODULE__)
  def models, do: Offering.models(__MODULE__)
  def offering(options), do: STS.offering(__MODULE__, options)
  def speech_protocol, do: TwoWay.protocol(LiveSession, %{account: Voices})

  def public_settings(_offer, public), do: public

  def settings(config),
    do: [
      model: config.model,
      voice: config.voice,
      language: config.language,
      turn_control: "provider"
    ]

  def public_options(options) do
    with {:ok, offer} <- offering(options), do: TwoWay.validate(offer, options)
  end

  def new(options) do
    with true <- Keyword.keyword?(options),
         [key] <- Keyword.get_values(options, :api_key),
         :ok <- APIKeyCredential.validate("api_key", %{"api_key" => key}),
         {:ok, public} <- public_options(Keyword.delete(options, :api_key)) do
      {:ok,
       %__MODULE__{
         model: public.model,
         api_key: key,
         voice: public.voice,
         language: public.language
       }}
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  def validate(%__MODULE__{} = config) do
    config = %{config | speech_ref: nil}
    options = config |> Map.from_struct() |> Map.delete(:speech_ref) |> Map.to_list()

    case new(options) do
      {:ok, ^config} -> :ok
      _invalid -> {:error, :invalid_configuration}
    end
  end

  def validate(_config), do: {:error, :invalid_configuration}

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

  # Some acknowledgements omit turn settings. An explicit rejection overrides
  # the transcription requested in session.start.
  def negotiate(%{"turns" => %{"transcription" => value}}) when value != true,
    do: {:error, :configuration_not_acknowledged}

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
