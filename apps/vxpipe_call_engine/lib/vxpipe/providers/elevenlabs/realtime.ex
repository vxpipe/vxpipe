defmodule Vxpipe.Providers.ElevenLabs.Realtime do
  @moduledoc "Pure configuration and bounded wire codec for ElevenLabs Realtime models."

  alias Vxpipe.CallEngine.Speech.{Models, Offering, TwoWay}
  alias Vxpipe.CallEngine.Speech.Realtime.{Configuration, Protocol}
  alias Vxpipe.Providers.ElevenLabs.{RealtimeSession, Voices}
  alias Vxpipe.Providers.APIKeyCredential

  @mini "eleven_realtime_v1_mini"
  @enforce_keys [:api_key, :model, :voice]
  @derive {Inspect, only: [:model, :voice]}
  defstruct @enforce_keys ++ [:speech_ref, system_prompt: "", tools: [], language: nil]

  def offerings do
    Offering.direct(:sts, :elevenlabs, __MODULE__, [
      Offering.entry(@mini, Models.ElevenRealtime, :v1_mini, true),
      Offering.entry("eleven_realtime_v1_max", Models.ElevenRealtime, :v1_max, false)
    ])
  end

  def models, do: Offering.models(__MODULE__)
  def offering(options), do: Offering.for_options(__MODULE__, options, @mini)
  def speech_protocol, do: TwoWay.protocol(RealtimeSession, %{account: Voices})

  def public_options(options) do
    with {:ok, offer} <- offering(options), do: TwoWay.validate(offer, options)
  end

  defdelegate public_settings(offer, public), to: Configuration
  defdelegate settings(config), to: Configuration
  defdelegate activate(config, activation, tools), to: Configuration

  def new(options) when is_list(options) do
    with true <- Keyword.keyword?(options),
         true <- length(options) == length(Enum.uniq(Keyword.keys(options))),
         {:ok, public} <-
           public_options(Keyword.drop(options, [:api_key, :system_prompt, :tools])),
         key = Keyword.get(options, :api_key),
         :ok <- APIKeyCredential.validate("api_key", %{"api_key" => key}),
         prompt = Keyword.get(options, :system_prompt, ""),
         tools = Keyword.get(options, :tools, []),
         :ok <- Protocol.validate_agent_config(prompt, tools) do
      {:ok,
       %__MODULE__{
         api_key: key,
         model: public.model,
         voice: public.voice,
         language: Map.get(public, :language),
         system_prompt: prompt,
         tools: tools
       }}
    else
      _invalid -> {:error, :invalid_configuration}
    end
  end

  def new(_options), do: {:error, :invalid_configuration}

  def validate(%__MODULE__{} = config) do
    config = %{config | speech_ref: nil}
    options = config |> Map.from_struct() |> Map.delete(:speech_ref) |> Map.to_list()

    case new(options) do
      {:ok, ^config} -> :ok
      _invalid -> {:error, :invalid_configuration}
    end
  end

  def validate(_config), do: {:error, :invalid_configuration}

  def acknowledged?(config, session) do
    get_in(session, ["model"]) == config.model and
      audio_output?(session) and
      get_in(session, ["audio", "input", "format", "type"]) == "audio/pcm" and
      get_in(session, ["audio", "input", "format", "rate"]) == 24_000 and
      is_map(get_in(session, ["audio", "input", "transcription"])) and
      get_in(session, ["audio", "output", "format", "type"]) == "audio/pcm" and
      get_in(session, ["audio", "input", "turn_detection", "type"]) == "semantic_vad" and
      get_in(session, ["audio", "input", "turn_detection", "create_response"]) == true and
      get_in(session, ["audio", "input", "turn_detection", "interrupt_response"]) == false
  rescue
    _malformed -> false
  end

  # An omitted echo retains the requested modalities. Text-only replies
  # cannot supply the native audio transcript used to settle playback.
  defp audio_output?(%{"output_modalities" => modes}), do: is_list(modes) and "audio" in modes
  defp audio_output?(_session), do: true

  def session(%__MODULE__{} = config) do
    %{
      "type" => "realtime",
      "model" => config.model,
      "instructions" => config.system_prompt,
      "output_modalities" => ["audio"],
      "audio" => %{
        "input" => %{
          "format" => %{"type" => "audio/pcm", "rate" => 24_000},
          "transcription" => if(config.language, do: %{"language" => config.language}, else: %{}),
          # ElevenLabs owns native turn detection and response generation.
          # Room policy remains the interruption owner.
          "turn_detection" => %{
            "type" => "semantic_vad",
            "create_response" => true,
            "interrupt_response" => false
          }
        },
        "output" => %{"format" => %{"type" => "audio/pcm"}, "voice" => config.voice}
      },
      "tools" => Enum.map(config.tools, &Protocol.tool/1)
    }
  end

  def automatic_continuation?, do: false
  def audio_frame_bytes, do: nil

  defdelegate decode(payload), to: Protocol
  defdelegate audio(pcm), to: Protocol
end
