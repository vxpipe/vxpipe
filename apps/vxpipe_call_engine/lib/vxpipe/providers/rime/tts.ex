defmodule Vxpipe.Providers.Rime.TTS do
  @moduledoc false

  alias Vxpipe.CallEngine.Speech.{ModelLanguages, Models.Coda, Offering, Synthesis, TimingSpans}
  alias Vxpipe.Providers.Rime.{TTSSession, Voices}

  @endpoint "wss://users-ws.rime.ai/ws3"
  @sample_rates [8_000, 16_000, 24_000, 48_000]
  @maximum_message_bytes 1_400_000
  @maximum_audio_bytes 1_048_576

  @enforce_keys [:api_key, :model, :speaker, :sample_rate]
  @derive {Inspect, only: [:model, :speaker, :sample_rate]}
  defstruct @enforce_keys ++ [:speech_ref, endpoint: @endpoint, language: nil]

  def offerings,
    do: Offering.direct(:tts, :rime, __MODULE__, [Offering.entry("coda", Coda, :coda, true)])

  def speech_protocol,
    do:
      Synthesis.persistent_protocol(TTSSession, {:rime_coda_tts, 1},
        sample_rates: @sample_rates,
        language_source: :parameter,
        named_only: false,
        voice_catalog: Voices
      )

  def models, do: Offering.models(__MODULE__)
  def offering(options), do: Offering.for_options(__MODULE__, options, "coda")

  def new(options) when is_list(options) do
    with true <- Offering.keywords?(options),
         {:ok, public} <- public_options(Keyword.drop(options, [:api_key])),
         api_key when is_binary(api_key) <- Keyword.get(options, :api_key),
         true <- byte_size(api_key) in 1..8_192,
         true <- Regex.match?(~r/\A[\x21-\x7E]+\z/, api_key) do
      {:ok, struct(__MODULE__, Map.put(public, :api_key, api_key))}
    else
      _invalid -> {:error, :invalid_configuration}
    end
  end

  def new(_options), do: {:error, :invalid_configuration}

  def public_options(options) do
    with {:ok, offer} <- offering(options), do: Synthesis.validate(offer, options)
  end

  def settings(config),
    do:
      ModelLanguages.option(Map.get(config, :language)) ++
        [model: config.model, speaker: config.speaker, sample_rate: config.sample_rate]

  def connection_options(%__MODULE__{} = config) do
    query =
      %{
        "speaker" => config.speaker,
        "modelId" => Offering.upstream(__MODULE__, config.model),
        "audioFormat" => "pcm",
        "samplingRate" => Integer.to_string(config.sample_rate),
        "segment" => "never"
      }
      |> ModelLanguages.put("lang", config.language)
      |> URI.encode_query()

    %{
      url: config.endpoint <> "?" <> query,
      headers: [{"Authorization", "Bearer " <> config.api_key}]
    }
  end

  def encode_text(text), do: encode_text(text, nil)

  def encode_text(text, context) when is_binary(text) do
    if Coda.valid_text?(text) do
      message = if context, do: %{"text" => text, "contextId" => context}, else: %{"text" => text}
      {:ok, JSON.encode!(message)}
    else
      {:error, :invalid_text}
    end
  end

  def encode_text(_text, _), do: {:error, :invalid_text}
  def encode_flush, do: JSON.encode!(%{"operation" => "flush"})
  def encode_clear, do: JSON.encode!(%{"operation" => "clear"})

  def decode(payload) when is_binary(payload) and byte_size(payload) <= @maximum_message_bytes do
    case JSON.decode(payload) do
      {:ok, %{"type" => "chunk", "data" => data}} when is_binary(data) ->
        case Base.decode64(data) do
          {:ok, audio} -> validate_audio(audio)
          :error -> {:error, :invalid_message}
        end

      {:ok, %{"type" => "done"}} ->
        :done

      {:ok, %{"type" => "timestamps", "contextId" => context, "word_timestamps" => data}}
      when is_binary(context) and is_map(data) ->
        case TimingSpans.seconds(:estimated_word, data["words"], data["start"], data["end"]) do
          nil -> :ignore
          timing -> {:timing, context, timing}
        end

      {:ok, %{"type" => "timestamps"}} ->
        :ignore

      {:ok, %{"type" => "error"}} ->
        {:error, :provider_failure}

      _other ->
        {:error, :invalid_message}
    end
  end

  def decode(_payload), do: {:error, :invalid_message}

  def validate_audio(audio) when is_binary(audio) do
    if byte_size(audio) > 0 and byte_size(audio) <= @maximum_audio_bytes and
         rem(byte_size(audio), 2) == 0,
       do: {:audio, audio},
       else: {:error, :invalid_message}
  end

  def validate_audio(_audio), do: {:error, :invalid_message}
end
