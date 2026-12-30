defmodule Vxpipe.Providers.FishAudio.STT do
  @moduledoc false
  @endpoint "wss://api.fish.audio/v1/asr/realtime"
  @enforce_keys [:api_key, :model, :encoding, :sample_rate]
  @derive {Inspect, only: [:model, :encoding, :sample_rate]}
  defstruct @enforce_keys ++ [speech_ref: nil, endpoint: @endpoint]

  alias Vxpipe.CallEngine.Speech.{Models, Offering, Recognition}
  alias Vxpipe.Providers.FishAudio

  @default "transcribe-stream-1"

  def offerings,
    do:
      Offering.direct(:stt, :fish_audio, __MODULE__, [
        Offering.entry(@default, Models.FishTranscribe, :stream_1, true)
      ])

  def speech_protocol,
    do: %{
      capability: :stt,
      session: FishAudio.STTSession,
      auth: :api_key,
      transport: {:wire, FishAudio.STTSocket},
      input: Recognition.Automatic,
      controls: [:finite_input, :force_end_turn],
      max_hints: 0,
      vad: true,
      boundary: :forced,
      provenance: :locally_measured,
      readiness: :provider_acknowledged,
      endpointing: :provider_gap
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

  def settings(config),
    do: [model: config.model, encoding: config.encoding, sample_rate: config.sample_rate]

  def connection_options(%__MODULE__{} = config) do
    {:ok, offer} = offering(model: config.model)

    %{
      url: config.endpoint,
      headers: [{"authorization", "Bearer " <> config.api_key}, {"model", offer.upstream}]
    }
  end

  def validate_audio(audio)
      when is_binary(audio) and byte_size(audio) in 1..32_000 and rem(byte_size(audio), 2) == 0,
      do: :ok

  def validate_audio(_audio), do: {:error, :invalid_audio}
end
