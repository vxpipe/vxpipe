defmodule Vxpipe.Providers.Soniox.STT do
  @moduledoc false
  alias Vxpipe.CallEngine.Speech.{Models, Offering, Recognition}
  alias Vxpipe.Providers.Soniox
  @derive {Inspect, only: [:model, :sample_rate]}
  defstruct [:speech_ref, :api_key, :endpoint, :model, :languages, :encoding, :sample_rate]

  @default "stt-rt-v6"

  def offerings,
    do:
      Offering.direct(:stt, :soniox, __MODULE__, [
        Offering.entry(@default, Models.SonioxSTT, :v6, true)
      ])

  def speech_protocol,
    do: %{
      capability: :stt,
      session: Soniox.STTSession,
      auth: :regional,
      input: Recognition,
      transport: {:wire, Soniox.STTSocket},
      controls: [:finite_input],
      max_hints: :all,
      vad: true,
      boundary: {:direct, :soniox, __MODULE__, [{@default, @default, Models.SonioxSTT, :v6}]},
      speech_start_evidence: :transcript,
      provenance: :locally_measured,
      readiness: :initialized,
      endpointing: :provider_semantic
    }

  def models, do: Offering.models(__MODULE__)
  def offering(options), do: Offering.for_options(__MODULE__, options, @default)

  def new(options) when is_list(options) do
    with true <- Keyword.keyword?(options),
         {:ok, public} <- public_options(Keyword.drop(options, [:api_key, :region])),
         key = Keyword.get(options, :api_key),
         region = Keyword.get(options, :region),
         :ok <- Soniox.Credential.validate("api_key", %{"api_key" => key, "region" => region}),
         {:ok, endpoints} <- Soniox.endpoints(region) do
      {:ok, struct(__MODULE__, Map.merge(public, %{api_key: key, endpoint: endpoints.stt}))}
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  def new(_), do: {:error, :invalid_configuration}

  def public_options(options) do
    with {:ok, offer} <- offering(options), do: Recognition.validate(offer, options)
  end

  def settings(config),
    do: [
      model: config.model,
      encoding: config.encoding,
      sample_rate: config.sample_rate,
      languages: config.languages
    ]

  def connection_options(config),
    do: %{url: config.endpoint, headers: [{"authorization", "Bearer " <> config.api_key}]}

  def start_payload(config) do
    {:ok, offer} = offering(model: config.model)
    start_payload(offer, config)
  end

  def start_payload(offer, config) do
    message = %{
      model: offer.upstream,
      audio_format: "pcm_s16le",
      sample_rate: config.sample_rate,
      num_channels: 1,
      enable_endpoint_detection: true,
      language_hints_strict: false
    }

    JSON.encode!(
      if config.languages == [],
        do: message,
        else: Map.put(message, :language_hints, config.languages)
    )
  end

  def validate_audio(audio)
      when is_binary(audio) and byte_size(audio) in 1..32_000 and rem(byte_size(audio), 2) == 0,
      do: :ok

  def validate_audio(_audio), do: {:error, :invalid_audio}
end
