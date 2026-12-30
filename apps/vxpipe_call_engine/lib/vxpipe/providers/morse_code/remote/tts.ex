defmodule Vxpipe.Providers.MorseCode.Remote.TTS do
  @moduledoc false
  alias Vxpipe.CallEngine.Speech.{Models.MorseTTS, Offering, Synthesis}
  alias Vxpipe.Providers.MorseCode.Remote.{Credential, Endpoint, TTSSession}

  @rates [8_000, 16_000, 24_000, 48_000]
  @enforce_keys [:api_key, :endpoint, :model, :voice, :sample_rate]
  @derive {Inspect, only: [:model, :voice, :sample_rate]}
  defstruct @enforce_keys ++ [speech_ref: nil]

  def offerings,
    do:
      Offering.direct(:tts, :morse_code_api, __MODULE__, [
        Offering.entry("morse_v1", MorseTTS, :v1, true)
      ])

  def models, do: Offering.models(__MODULE__)
  def offering(options), do: Offering.for_options(__MODULE__, options, "morse_v1")
  defdelegate settings(config), to: Synthesis, as: :voice_settings

  def cache_scope(%__MODULE__{endpoint: origin}), do: origin

  def speech_protocol,
    do:
      Synthesis.context_protocol(TTSSession, {:morse_code_api_tts, 1},
        auth: :origin,
        sample_rates: @rates,
        language_source: :none,
        named_only: true,
        voice_catalog: :finite
      )

  def new(options) do
    if Keyword.keyword?(options) and Keyword.has_key?(options, :base_url) do
      new(options, nil)
    else
      with {:ok, endpoint} <- Endpoint.configured(), do: new(options, endpoint)
    end
  end

  # The second argument is a privately resolved origin, never a flow option.
  def new(options, endpoint) when is_list(options) do
    with true <- Offering.keywords?(options),
         {:ok, public} <- public_options(Keyword.drop(options, [:api_key, :base_url])) do
      case Keyword.fetch(options, :base_url) do
        {:ok, origin} when is_binary(origin) ->
          with {:ok, tenant} <- Endpoint.resolve_tenant_origin(origin),
               :ok <- optional_legacy_key(Keyword.get(options, :api_key)) do
            {:ok, struct(__MODULE__, Map.merge(public, %{api_key: nil, endpoint: tenant.http}))}
          else
            _invalid -> {:error, :invalid_configuration}
          end

        :error ->
          with %Endpoint{} <- endpoint,
               key <- Keyword.get(options, :api_key),
               :ok <- Credential.validate("api_key", %{"api_key" => key}) do
            {:ok, struct(__MODULE__, Map.merge(public, %{api_key: key, endpoint: endpoint.http}))}
          else
            _invalid -> {:error, :invalid_configuration}
          end

        {:ok, _invalid} ->
          {:error, :invalid_configuration}
      end
    else
      _invalid -> {:error, :invalid_configuration}
    end
  end

  def new(_options, _endpoint), do: {:error, :invalid_configuration}

  def public_options(options) do
    with {:ok, offer} <- offering(options), do: Synthesis.validate(offer, options)
  end

  def validate_text(text) do
    if MorseTTS.valid_text?(text), do: :ok, else: {:error, :invalid_text}
  end

  def connection_options(%__MODULE__{} = config) do
    uri = URI.new!(config.endpoint)
    scheme = if uri.scheme == "https", do: "wss", else: "ws"

    url =
      %{
        uri
        | scheme: scheme,
          path: "/v1/text-to-speech/#{config.voice}/multi-stream-input",
          query:
            URI.encode_query(%{
              model_id: Offering.upstream(__MODULE__, config.model),
              output_format: "pcm_#{config.sample_rate}",
              auto_mode: true,
              inactivity_timeout: 180
            })
      }
      |> URI.to_string()

    %{url: url, headers: []}
  end

  def new_context_id,
    do: {:ok, "ctx_" <> Base.encode16(:crypto.strong_rand_bytes(9), case: :lower)}

  def open_utterance(%__MODULE__{}, context, text)
      when is_binary(context) and is_binary(text) do
    [
      JSON.encode!(%{"text" => " ", "context_id" => context}),
      JSON.encode!(%{"text" => text, "context_id" => context}),
      JSON.encode!(%{"context_id" => context, "flush" => true}),
      JSON.encode!(%{"context_id" => context, "close_context" => true})
    ]
  end

  def close_utterance(%__MODULE__{}, context) when is_binary(context),
    do: JSON.encode!(%{"context_id" => context, "close_context" => true})

  def close_socket(%__MODULE__{}), do: JSON.encode!(%{"close_socket" => true})

  def keepalive_payload(%__MODULE__{}, context) when is_binary(context),
    do: JSON.encode!(%{"text" => "", "context_id" => context})

  def decode_frame(payload) when is_binary(payload) and byte_size(payload) <= 2_097_152 do
    case JSON.decode(payload) do
      {:ok, %{"audio" => encoded, "contextId" => context} = frame}
      when is_binary(encoded) and is_binary(context) ->
        with {:ok, pcm} <- Base.decode64(encoded),
             {:audio, pcm} <- validate_audio(pcm) do
          if Map.get(frame, "isFinal") == true,
            do: {:ok, {:audio_final, context, pcm}},
            else: {:ok, {:audio, context, pcm}}
        else
          _invalid -> {:error, :invalid_message}
        end

      {:ok, %{"isFinal" => true, "contextId" => context}} when is_binary(context) ->
        {:ok, {:final, context}}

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

  defp optional_legacy_key(nil), do: :ok
  defp optional_legacy_key(key), do: Credential.validate("api_key", %{"api_key" => key})
end
