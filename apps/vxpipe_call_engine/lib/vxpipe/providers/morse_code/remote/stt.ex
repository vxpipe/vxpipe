defmodule Vxpipe.Providers.MorseCode.Remote.STT do
  @moduledoc false
  alias Vxpipe.CallEngine.Speech.{Models, Offering, Recognition}
  alias Vxpipe.Providers.ElevenLabs.STTProtocol
  alias Vxpipe.Providers.MorseCode.Remote.{Credential, Endpoint, STTSession, STTSocket}

  @enforce_keys [:api_key, :endpoint, :model, :encoding, :sample_rate]
  @derive {Inspect, only: [:model, :encoding, :sample_rate]}
  defstruct @enforce_keys ++ [:speech_ref]

  @default "morse_stt_v1"

  def offerings,
    do:
      Offering.direct(:stt, :morse_code_api, __MODULE__, [
        Offering.entry(@default, Models.MorseTranscribe, :v1, true)
      ])

  def speech_protocol,
    do: %{
      capability: :stt,
      session: STTSession,
      auth: :origin,
      transport: {:wire, STTSocket},
      input: Recognition.Automatic,
      controls: [],
      max_hints: 0,
      vad: true,
      boundary:
        {:direct, :morse_code_api, __MODULE__,
         [{@default, @default, Models.MorseTranscribe, :v1}]},
      provenance: :locally_measured,
      readiness: :provider_acknowledged,
      endpointing: :provider_gap,
      speech_start_evidence: :transcript
    }

  def models, do: Offering.models(__MODULE__)
  def offering(options), do: Offering.for_options(__MODULE__, options, @default)

  def new(options) do
    if Keyword.keyword?(options) and Keyword.has_key?(options, :base_url) do
      new(options, nil)
    else
      with {:ok, endpoint} <- Endpoint.configured(), do: new(options, endpoint)
    end
  end

  def new(options, endpoint) when is_list(options) do
    with true <- Offering.keywords?(options),
         {:ok, public} <- public_options(Keyword.drop(options, [:api_key, :base_url])) do
      case Keyword.fetch(options, :base_url) do
        {:ok, origin} when is_binary(origin) ->
          with {:ok, tenant} <- Endpoint.resolve_tenant_origin(origin),
               :ok <- optional_legacy_key(Keyword.get(options, :api_key)) do
            {:ok,
             struct(__MODULE__, Map.merge(public, %{api_key: nil, endpoint: tenant.websocket}))}
          else
            _invalid -> {:error, :invalid_configuration}
          end

        :error ->
          with %Endpoint{} <- endpoint,
               key <- Keyword.get(options, :api_key),
               :ok <- Credential.validate("api_key", %{"api_key" => key}) do
            {:ok,
             struct(__MODULE__, Map.merge(public, %{api_key: key, endpoint: endpoint.websocket}))}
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
    with {:ok, offer} <- offering(options), do: Recognition.validate(offer, options)
  end

  def settings(config),
    do: [model: config.model, encoding: config.encoding, sample_rate: config.sample_rate]

  def connection_options(%__MODULE__{} = config) do
    {:ok, offer} = offering(model: config.model)

    query =
      profile(offer)
      |> Map.delete("sample_rate")
      |> Map.merge(%{"include_timestamps" => false, "enable_logging" => false})
      |> URI.encode_query()

    %{
      url: config.endpoint <> "/v1/speech-to-text/realtime?" <> query,
      headers: if(is_nil(config.api_key), do: [], else: [{"xi-api-key", config.api_key}])
    }
  end

  defdelegate encode_audio(audio), to: STTProtocol
  defdelegate keepalive(), to: STTProtocol

  def decode(payload) do
    case STTProtocol.decode(payload) do
      {:ok, {:ready, session_id, config}} ->
        {:ok, offer} = offering([])

        if Enum.all?(profile(offer), fn {key, value} -> Map.fetch(config, key) == {:ok, value} end),
           do: {:ok, {:ready, session_id}},
           else: {:error, :invalid_message}

      event ->
        event
    end
  end

  defp profile(offer) do
    %{
      "model_id" => offer.upstream,
      "sample_rate" => 16_000,
      "audio_format" => "pcm_16000",
      "commit_strategy" => "vad",
      "vad_silence_threshold_secs" => offer.model.silence_seconds(offer.variant)
    }
  end

  defp optional_legacy_key(nil), do: :ok
  defp optional_legacy_key(key), do: Credential.validate("api_key", %{"api_key" => key})
end
