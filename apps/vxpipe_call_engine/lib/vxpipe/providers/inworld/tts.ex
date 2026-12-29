defmodule Vxpipe.Providers.Inworld.TTS do
  @moduledoc false
  alias Vxpipe.CallEngine.Speech.{
    ModelLanguages,
    Models.InworldTTS,
    Offering,
    Synthesis,
    TimingSpans
  }

  alias Vxpipe.Providers.Inworld.{TTSSession, Voices}

  @model "inworld-tts-2"

  @endpoint "wss://api.inworld.ai/tts/v1/voice:streamBidirectional"
  @enforce_keys [:api_key, :model, :voice, :sample_rate]
  @derive {Inspect, only: [:model, :voice, :sample_rate]}
  defstruct @enforce_keys ++ [speech_ref: nil, language: nil]

  def offerings,
    do:
      Offering.direct(:tts, :inworld, __MODULE__, [
        Offering.entry(@model, InworldTTS, :v2, true)
      ])

  def speech_protocol,
    do:
      Synthesis.context_protocol(TTSSession, {:inworld_tts, 1},
        auth: :api_key,
        sample_rates: [8_000, 16_000, 24_000, 48_000],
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

  defdelegate validate_text(text), to: InworldTTS

  def connection_options(%__MODULE__{api_key: key}),
    do: %{url: @endpoint, headers: [{"authorization", "Basic " <> key}]}

  def new_context_id,
    do: {:ok, "ctx_" <> Base.encode16(:crypto.strong_rand_bytes(9), case: :lower)}

  def open_utterance(%__MODULE__{} = config, context, text)
      when is_binary(context) and is_binary(text) do
    create =
      ModelLanguages.put(
        %{
          timestampType: "WORD",
          timestampTransportStrategy: "ASYNC",
          modelId: Offering.upstream(__MODULE__, config.model),
          voiceId: config.voice,
          audioConfig: %{audioEncoding: "PCM", sampleRateHertz: config.sample_rate}
        },
        :language,
        config.language
      )

    [
      JSON.encode!(%{contextId: context, create: create}),
      JSON.encode!(%{contextId: context, sendText: %{text: text}}),
      close_utterance(config, context)
    ]
  end

  def close_utterance(_config, context),
    do: JSON.encode!(%{contextId: context, closeContext: %{}})

  def cancel_utterance(_config, context),
    do: JSON.encode!(%{contextId: context, cancelContext: %{}})

  def close_socket(_config), do: nil
  def keepalive_payload(_config, _context), do: nil

  def decode_frame(payload) when is_binary(payload) and byte_size(payload) <= 1_500_000 do
    case JSON.decode(payload) do
      {:ok, %{"result" => %{"status" => %{"code" => code}}}} when code != 0 ->
        {:error, :provider_failure}

      {:ok, %{"result" => %{"contextId" => context} = event}} when is_binary(context) ->
        decode_event(event, context)

      _ ->
        {:error, :invalid_message}
    end
  end

  def decode_frame(_), do: {:error, :invalid_message}

  defp decode_event(%{"audioChunk" => %{"audioContent" => "", "timestampInfo" => info}}, context),
    do: timing_event(info, context)

  defp decode_event(%{"audioChunk" => %{"audioContent" => encoded} = chunk}, context)
       when is_binary(encoded) do
    with {:ok, pcm} <- Base.decode64(encoded), {:audio, pcm} <- validate_audio(pcm) do
      TimingSpans.audio({:audio, context, pcm}, :flush, timing(chunk["timestampInfo"]))
    else
      _ -> {:error, :invalid_message}
    end
  end

  defp decode_event(%{"audioChunk" => %{"timestampInfo" => info}}, context),
    do: timing_event(info, context)

  defp decode_event(%{"timestampInfo" => info}, context), do: timing_event(info, context)
  defp decode_event(%{"contextClosed" => %{}}, context), do: {:ok, {:final, context}}
  defp decode_event(%{"contextCreated" => %{}}, _), do: {:ok, :ignore}
  defp decode_event(%{"flushCompleted" => %{}}, id), do: {:ok, {:timing, id, :flush_completed}}
  defp decode_event(_, _), do: {:error, :invalid_message}

  defp timing_event(info, context) do
    case timing(info) do
      nil -> {:ok, :ignore}
      spans -> {:ok, {:timing, context, {:flush, spans}}}
    end
  end

  defp timing(%{"wordAlignment" => %{} = data}),
    do:
      TimingSpans.seconds(
        :word,
        data["words"],
        data["wordStartTimeSeconds"],
        data["wordEndTimeSeconds"]
      )

  defp timing(_), do: nil

  def validate_audio(audio) when is_binary(audio) do
    if byte_size(audio) > 0 and byte_size(audio) <= 1_048_576 and rem(byte_size(audio), 2) == 0,
      do: {:audio, audio},
      else: {:error, :invalid_message}
  end

  def validate_audio(_audio), do: {:error, :invalid_message}
end
