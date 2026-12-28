defmodule Vxpipe.Providers.ElevenLabs.Realtime do
  @moduledoc "Pure configuration and bounded wire codec for ElevenLabs Realtime models."

  alias Vxpipe.CallEngine.Speech.Model
  alias Vxpipe.CallEngine.Speech.Realtime.Protocol
  alias Vxpipe.Providers.APIKeyCredential

  @enforce_keys [:api_key, :model, :voice]
  @derive {Inspect, only: [:model, :voice]}
  defstruct @enforce_keys ++ [system_prompt: "", tools: [], language: nil]

  def models do
    [
      Model.new(
        "eleven_realtime_v1_mini",
        "Eleven Realtime v1 Mini",
        true,
        Model.free_voice("brian")
      ),
      Model.new(
        "eleven_realtime_v1_max",
        "Eleven Realtime v1 Max",
        false,
        Model.free_voice("brian")
      )
    ]
  end

  def public_options(options) when is_list(options) do
    with true <- Keyword.keyword?(options),
         true <- length(options) == length(Enum.uniq(Keyword.keys(options))),
         {:ok, options} <-
           Keyword.validate(options,
             model: "eleven_realtime_v1_mini",
             voice: "brian",
             language: nil,
             turn_control: "provider"
           ),
         model = Keyword.fetch!(options, :model),
         true <- Model.supported?(models(), model),
         language = Keyword.fetch!(options, :language),
         true <-
           is_nil(language) or
             (is_binary(language) and Regex.match?(~r/\A[a-z]{2,3}(-[a-z]{2})?\z/, language)),
         voice = Keyword.fetch!(options, :voice),
         true <-
           is_binary(voice) and byte_size(voice) in 1..64 and
             Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, voice),
         "provider" <- Keyword.fetch!(options, :turn_control) do
      {:ok,
       Map.merge(Map.new(language_options(language)), %{
         model: model,
         voice: voice,
         turn_control: "provider",
         input_sample_rate: 24_000,
         output_sample_rate: 24_000
       })}
    else
      _invalid -> {:error, :invalid_configuration}
    end
  end

  def public_options(_options), do: {:error, :invalid_configuration}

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
    case new(Map.to_list(Map.from_struct(config))) do
      {:ok, ^config} -> :ok
      _invalid -> {:error, :invalid_configuration}
    end
  end

  def validate(_config), do: {:error, :invalid_configuration}

  def language_options(nil), do: []
  def language_options(code), do: [language: code]

  def acknowledged?(config, session) do
    get_in(session, ["model"]) == config.model and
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
