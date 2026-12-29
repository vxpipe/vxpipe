defmodule Vxpipe.Providers.Cartesia.TTS do
  @moduledoc false
  alias Vxpipe.CallEngine.Speech.{Models.Sonic, Offering, Synthesis, TimingSpans}
  alias Vxpipe.Providers.Cartesia.{TTSSession, Voices}

  @endpoint "https://api.cartesia.ai/tts/bytes"
  @websocket_endpoint "wss://api.cartesia.ai/tts/websocket"
  @cartesia_version "2026-08-14"
  @rates [8_000, 16_000, 24_000, 48_000]
  @enforce_keys [:api_key, :model, :voice, :sample_rate]
  @derive {Inspect, only: [:model, :voice, :sample_rate]}
  defstruct @enforce_keys ++ [:speech_ref, endpoint: @endpoint, language: nil]

  @default "sonic-3.6"

  def offerings do
    host = %{capability: :tts, provider: :cartesia, protocols: [__MODULE__], limits: []}

    Offering.new(host, [protocol: __MODULE__, encoding: :language], [
      Offering.entry(@default, Sonic, :v3_6, true, encoding: :locale),
      Offering.entry("sonic-3.6-2026-08-27", Sonic, :v3_6_2026_08_27, false, encoding: :locale),
      Offering.entry("sonic-3.5", Sonic, :v3_5, false),
      Offering.entry("sonic-3", Sonic, :v3, false)
    ])
  end

  def speech_protocol,
    do:
      Synthesis.context_protocol(TTSSession, {:cartesia_tts, 1},
        sample_rates: @rates,
        language_source: :parameter,
        named_only: false,
        voice_catalog: Voices
      )

  def valid_encoding?(setting), do: setting in [:locale, :language]
  def models, do: Offering.models(__MODULE__)
  def offering(options), do: Offering.for_options(__MODULE__, options, @default)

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
  defdelegate validate_text(text), to: Sonic

  def cartesia_version, do: @cartesia_version

  def connection_options(%__MODULE__{} = config) do
    %{
      url: websocket_url(config) <> "?cartesia_version=" <> @cartesia_version,
      headers: [
        {"authorization", "Bearer " <> config.api_key},
        {"cartesia-version", @cartesia_version}
      ]
    }
  end

  def new_context_id,
    do: {:ok, "ctx_" <> Base.encode16(:crypto.strong_rand_bytes(9), case: :lower)}

  def open_utterance(%__MODULE__{} = config, context, text)
      when is_binary(context) and is_binary(text) do
    {:ok, offer} = offering(model: config.model)

    [
      JSON.encode!(
        Map.merge(language_field(offer.encoding, config.language), %{
          "model_id" => offer.upstream,
          "add_timestamps" => true,
          "transcript" => text,
          "voice" => %{"id" => config.voice},
          "output_format" => %{
            "container" => "raw",
            "encoding" => "pcm_s16le",
            "sample_rate" => config.sample_rate
          },
          "context_id" => context,
          "continue" => false
        })
      )
    ]
  end

  defp language_field(_, nil), do: %{}
  defp language_field(:locale, code), do: %{"locale" => code}
  defp language_field(:language, code), do: %{"language" => code}

  def close_utterance(%__MODULE__{}, context) when is_binary(context),
    do: JSON.encode!(%{"context_id" => context, "cancel" => true})

  def close_socket(%__MODULE__{}), do: nil
  def keepalive_payload(%__MODULE__{}, _context), do: nil

  def decode_frame(payload) when is_binary(payload) and byte_size(payload) <= 65_536 do
    case JSON.decode(payload) do
      {:ok, %{"type" => "chunk", "data" => encoded, "done" => done, "context_id" => context}}
      when is_binary(encoded) and is_binary(context) and is_boolean(done) ->
        with {:ok, pcm} <- Base.decode64(encoded),
             {:audio, pcm} <- validate_audio(pcm) do
          if done,
            do: {:ok, {:audio_final, context, pcm}},
            else: {:ok, {:audio, context, pcm}}
        else
          _invalid -> {:error, :invalid_message}
        end

      {:ok, %{"type" => "done", "done" => true, "context_id" => context}}
      when is_binary(context) ->
        {:ok, {:final, context}}

      {:ok, %{"type" => "timestamps", "context_id" => id, "word_timestamps" => data}}
      when is_binary(id) and is_map(data) ->
        case TimingSpans.seconds(:word, data["words"], data["start"], data["end"]) do
          nil -> {:ok, :ignore}
          timing -> {:ok, {:timing, id, timing}}
        end

      {:ok, %{"type" => type}} when type in ["timestamps", "phoneme_timestamps", "flush_done"] ->
        {:ok, :ignore}

      {:ok, %{"type" => "error"}} ->
        {:error, :provider_failure}

      _other ->
        {:error, :invalid_message}
    end
  end

  def decode_frame(_payload), do: {:error, :invalid_message}

  def validate_audio(audio) when is_binary(audio) do
    if byte_size(audio) > 0 and byte_size(audio) <= 1_048_576 and rem(byte_size(audio), 2) == 0,
      do: {:audio, audio},
      else: {:error, :invalid_message}
  end

  def validate_audio(_audio), do: {:error, :invalid_message}

  defp websocket_url(%__MODULE__{endpoint: @endpoint}), do: @websocket_endpoint

  defp websocket_url(%__MODULE__{endpoint: endpoint}) do
    uri = URI.new!(endpoint)
    scheme = if uri.scheme == "https", do: "wss", else: "ws"

    %{uri | scheme: scheme, path: "/tts/websocket", userinfo: nil, fragment: nil, query: nil}
    |> URI.to_string()
  end
end
