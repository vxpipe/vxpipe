defmodule Vxpipe.Providers.FishAudio.Realtime do
  @moduledoc "Pure configuration and bounded wire codec for FishAudio Realtime models."

  alias Vxpipe.CallEngine.Speech.{Model, ModelLanguages}
  alias Vxpipe.Providers.FishAudio.RealtimeConnection
  alias Vxpipe.CallEngine.Speech.Realtime.Protocol
  alias Vxpipe.Providers.APIKeyCredential

  @enforce_keys [:api_key, :model, :voice]
  @derive {Inspect, only: [:model, :voice]}
  defstruct @enforce_keys ++ [system_prompt: "", tools: [], language: nil]

  @model "realtime-1-mini"
  @voice "2321552f1b0d4120b89e59a108bfa9d7"
  @pcm %{"type" => "audio/pcm", "rate" => 24_000}

  def models, do: [Model.new(@model, "Realtime1-Mini", true, Model.free_voice(@voice))]

  def connect(config, _options) do
    with :ok <- validate(config) do
      {:ok,
       %RealtimeConnection{
         url: "wss://api.fish.audio/v1/realtime?model=" <> @model,
         headers: [{"authorization", "Bearer " <> config.api_key}]
       }}
    end
  end

  def public_options(options) when is_list(options) do
    with true <- Keyword.keyword?(options),
         true <- length(options) == length(Enum.uniq(Keyword.keys(options))),
         {:ok, options} <-
           Keyword.validate(options,
             model: @model,
             voice: @voice,
             language: nil,
             turn_control: "provider"
           ),
         model = Keyword.fetch!(options, :model),
         true <- Model.supported?(models(), model),
         language = Keyword.fetch!(options, :language),
         true <- is_nil(language) or ModelLanguages.valid?(:sts, "fish_audio", model, [language]),
         voice = Keyword.fetch!(options, :voice),
         true <- is_binary(voice) and Regex.match?(~r/\A[0-9a-f]{32}\z/, voice),
         "provider" <- Keyword.fetch!(options, :turn_control) do
      {:ok,
       Map.merge(Map.new(language_options(language)), %{
         model: model,
         voice: voice,
         turn_control: "provider",
         input_sample_rate: 16_000,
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

  def session(config) do
    %{
      "type" => "realtime",
      "instructions" => config.system_prompt,
      "output_modalities" => ["audio"],
      "fish" => %{
        "language" => spoken_language(config.language),
        "clock" => "wall",
        "include_reasoning" => false
      },
      "audio" => %{
        "input" => %{
          "format" => %{@pcm | "rate" => 16_000},
          "transcription" => transcription(config.language),
          "turn_detection" => %{
            "type" => "semantic_vad",
            "create_response" => true,
            "interrupt_response" => false
          }
        },
        "output" => %{"format" => @pcm, "voice" => config.voice}
      },
      "tools" => Enum.map(config.tools, &Protocol.tool/1)
    }
  end

  defp spoken_language(nil), do: "auto"
  defp spoken_language(code) when code in ~w(en-US en-GB es-MX fr-CA pt-BR zh-TW), do: code
  defp spoken_language(code), do: code |> String.split("-", parts: 2) |> hd()

  defp transcription(nil), do: %{}

  defp transcription(code) do
    case String.split(code, "-", parts: 2) do
      [language | _] when byte_size(language) == 2 -> %{"language" => language}
      _ -> %{}
    end
  end

  @doc false
  def selected_model?(model), do: model == @model or model == :omitted

  def acknowledged?(config, actual) do
    selected_model?(Map.get(actual, "model", :omitted)) and matches?(session(config), actual)
  end

  defp matches?(expected, actual) when is_map(expected) and is_map(actual),
    do: Enum.all?(expected, fn {key, value} -> matches?(value, Map.get(actual, key)) end)

  defp matches?(expected, actual), do: expected == actual

  def decode(payload), do: Protocol.decode(payload, &decode_event/2)

  defp decode_event("session.created", %{
         "session" => %{"type" => "realtime", "id" => id, "audio" => audio} = session
       })
       when is_binary(id) and byte_size(id) in 1..256 and is_map(audio) do
    if selected_model?(Map.get(session, "model", :omitted)),
      do: {:ok, :configure},
      else: {:error, :invalid_message}
  end

  defp decode_event("session.updated", %{"session" => session}) when is_map(session),
    do: {:ok, {:configured, session}}

  defp decode_event("input_audio_buffer.speech_stopped", _message), do: {:ok, :ignored}

  defp decode_event("input_audio_buffer.committed", %{"item_id" => id})
       when is_binary(id) and byte_size(id) in 1..256, do: {:ok, {:speech_stopped, id}}

  defp decode_event("conversation.item.input_audio_transcription.failed", %{"item_id" => id})
       when is_binary(id) and byte_size(id) in 1..256, do: {:ok, {:input_transcript, id, ""}}

  defp decode_event(type, _)
       when type in ["input_audio_buffer.committed", "session.created", "session.updated"],
       do: {:error, :invalid_message}

  defp decode_event(type, message), do: Protocol.decode_event(type, message)

  def automatic_continuation?, do: true
  def audio_frame_bytes, do: 640
end
