defmodule Vxpipe.Providers.Soniox.TTS do
  @moduledoc false
  alias Vxpipe.CallEngine.Speech.{Models.SonioxTTS, Offering, Synthesis, TimingSpans}
  alias Vxpipe.Providers.Soniox
  alias Vxpipe.Providers.Soniox.{TTSSession, Voices}

  @model "tts-rt-v2"
  @derive {Inspect, only: [:model, :sample_rate]}
  defstruct [:speech_ref, :api_key, :endpoint, :model, :voice, :language, :sample_rate]

  def offerings,
    do:
      Offering.direct(:tts, :soniox, __MODULE__, [
        Offering.entry(@model, SonioxTTS, :v2, true)
      ])

  def speech_protocol,
    do:
      Synthesis.context_protocol(TTSSession, {:soniox_tts, 1},
        auth: :regional,
        sample_rates: [8_000, 16_000, 24_000, 48_000],
        language_source: :parameter,
        named_only: false,
        voice_catalog: Voices
      )

  def models, do: Offering.models(__MODULE__)
  def offering(options), do: Offering.for_options(__MODULE__, options, @model)

  def new(options) when is_list(options) do
    with true <- Offering.keywords?(options),
         {:ok, public} <- public_options(Keyword.drop(options, [:api_key, :region])),
         key = Keyword.get(options, :api_key),
         region = Keyword.get(options, :region),
         :ok <- Soniox.Credential.validate("api_key", %{"api_key" => key, "region" => region}),
         {:ok, endpoints} <- Soniox.endpoints(region) do
      {:ok, struct(__MODULE__, Map.merge(public, %{api_key: key, endpoint: endpoints.tts}))}
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  def new(_), do: {:error, :invalid_configuration}

  def public_options(options) do
    with {:ok, offer} <- offering(options), do: Synthesis.validate(offer, options)
  end

  defdelegate settings(config), to: Synthesis, as: :required_voice_settings

  def connection_options(config),
    do: %{url: config.endpoint, headers: [{"authorization", "Bearer " <> config.api_key}]}

  defdelegate validate_text(text), to: SonioxTTS

  def new_context_id, do: {:ok, Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)}

  def open_utterance(config, id, text) do
    [
      JSON.encode!(%{
        stream_id: id,
        model: Offering.upstream(__MODULE__, config.model),
        language: config.language,
        voice: config.voice,
        sample_rate: config.sample_rate,
        return_timestamps: true,
        audio_format: "pcm_s16le"
      }),
      JSON.encode!(%{stream_id: id, text: text, text_end: true})
    ]
  end

  def close_utterance(_, id), do: JSON.encode!(%{stream_id: id, cancel: true})
  def close_socket(_), do: nil
  def keepalive_payload(_, _), do: ~s({"keep_alive":true})

  def decode_frame(payload) when is_binary(payload) and byte_size(payload) <= 1_500_000 do
    case JSON.decode(payload) do
      {:ok, %{"error_code" => _, "stream_id" => id} = response} when is_binary(id) ->
        {:ok, {:stream_error, id, error_reason(response["error_type"])}}

      {:ok, %{"error_code" => _}} ->
        {:error, :provider_failure}

      {:ok, %{"stream_id" => id, "terminated" => true}} when is_binary(id) ->
        {:ok, {:terminated, id}}

      {:ok, %{"stream_id" => id, "audio" => "", "audio_end" => true}} when is_binary(id) ->
        {:ok, {:audio_end, id}}

      {:ok, %{"stream_id" => id, "audio" => encoded} = frame}
      when is_binary(id) and is_binary(encoded) ->
        with {:ok, pcm} <- Base.decode64(encoded),
             {:audio, pcm} <- validate_audio(pcm) do
          kind = if frame["audio_end"] == true, do: :last_audio, else: :audio
          TimingSpans.audio({kind, id, pcm}, :stream, timing(frame["timestamps"]))
        else
          _ -> {:error, :invalid_message}
        end

      _ ->
        {:error, :invalid_message}
    end
  end

  def decode_frame(_), do: {:error, :invalid_message}

  defp timing(%{} = data),
    do:
      TimingSpans.seconds(
        :character,
        data["characters"],
        data["character_start_times_seconds"],
        data["character_end_times_seconds"]
      )

  defp timing(_), do: nil

  defp error_reason("max_audio_duration_reached"), do: :audio_truncated
  defp error_reason("request_timeout"), do: :provider_timeout

  defp error_reason(type)
       when type in [
              "max_concurrent_streams_reached",
              "limit_exceeded",
              "max_concurrent_connections_reached"
            ],
       do: :provider_capacity

  defp error_reason(_), do: :session_failed

  def validate_audio(audio)
      when is_binary(audio) and byte_size(audio) in 1..1_048_576 and rem(byte_size(audio), 2) == 0,
      do: {:audio, audio}

  def validate_audio(_), do: {:error, :invalid_message}
end
