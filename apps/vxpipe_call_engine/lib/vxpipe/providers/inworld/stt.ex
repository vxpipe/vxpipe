defmodule Vxpipe.Providers.Inworld.STT do
  @moduledoc false
  @endpoint "wss://api.inworld.ai/stt/v1/transcribe:streamBidirectional"
  @enforce_keys [:api_key, :model, :encoding, :sample_rate]
  @derive {Inspect, only: [:model, :encoding, :sample_rate]}
  defstruct @enforce_keys ++
              [speech_ref: nil, endpoint: @endpoint, language: nil, turn_detection: :automatic]

  alias Vxpipe.CallEngine.Speech.{ModelLanguages, Models, Offering, Recognition}
  alias Vxpipe.Providers.Inworld

  @default "inworld/inworld-stt-1"

  def offerings,
    do:
      Offering.direct(:stt, :inworld, __MODULE__, [
        Offering.entry(@default, Models.InworldSTT, :v1, true)
      ])

  def speech_protocol,
    do: %{
      capability: :stt,
      session: Inworld.STTSession,
      auth: :api_key,
      transport: {:wire, Inworld.STTSocket},
      input: Recognition.TurnDetection,
      controls: [:finite_input, :force_end_turn],
      max_hints: 1,
      vad: true,
      boundary: :forced,
      provenance: :locally_measured,
      readiness: :initialized,
      endpointing: :provider_semantic
    }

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
    with {:ok, offer} <- offering(options), do: Recognition.validate(offer, options)
  end

  def connection_options(%__MODULE__{} = config) do
    %{url: config.endpoint, headers: [{"authorization", "Basic " <> config.api_key}]}
  end

  def settings(config),
    do:
      Map.take(config, [:model, :encoding, :sample_rate, :language, :turn_detection])
      |> Map.to_list()

  def setup(config) do
    {:ok, offer} = offering(model: config.model)

    fields = %{
      modelId: offer.upstream,
      audioEncoding: "LINEAR16",
      sampleRateHertz: 16_000,
      numberOfChannels: 1
    }

    fields = ModelLanguages.put(fields, :language, config.language)

    fields =
      if config.turn_detection == :manual,
        do: Map.put(fields, :inworldSttV1Config, %{vadThreshold: 0}),
        else: fields

    JSON.encode!(%{transcribeConfig: fields})
  end

  def validate_audio(audio)
      when is_binary(audio) and byte_size(audio) in 1..32_000 and rem(byte_size(audio), 2) == 0,
      do: :ok

  def validate_audio(_audio), do: {:error, :invalid_audio}

  def decode(payload) when is_binary(payload) and byte_size(payload) <= 262_144 do
    case JSON.decode(payload) do
      {:ok, %{"error" => _}} ->
        {:error, :provider_failure}

      {:ok, %{"result" => %{"transcription" => %{"transcript" => text} = result}}}
      when is_binary(text) and byte_size(text) <= 65_536 ->
        case Map.get(result, "isFinal", false) do
          true -> {:ok, {:final, text}}
          false -> {:ok, {:partial, text}}
          _ -> {:error, :invalid_message}
        end

      {:ok, %{"result" => %{"speechStarted" => %{}}}} ->
        {:ok, :start}

      {:ok, %{"result" => %{"speechStopped" => %{}}}} ->
        {:ok, :ignore}

      {:ok, %{"result" => %{"usage" => %{"transcribedAudioMs" => duration, "modelId" => model}}}}
      when is_integer(duration) and duration >= 0 and is_binary(model) ->
        {:ok, {:usage, model}}

      {:ok, %{"result" => %{"usage" => %{}}}} ->
        {:ok, :ignore}

      _ ->
        {:error, :invalid_message}
    end
  end

  def decode(_), do: {:error, :invalid_message}
end
