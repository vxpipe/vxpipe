defmodule Vxpipe.Providers.Cartesia.STT do
  @moduledoc false
  @endpoint "wss://api.cartesia.ai/stt/turns/websocket"
  @types %{
    "connected" => :ready,
    "turn.start" => :speech_started,
    "turn.update" => :transcript,
    "turn.eager_end" => :eager_turn_ended,
    "turn.resume" => :turn_resumed,
    "turn.end" => :turn_ended
  }
  @enforce_keys [:api_key, :model, :encoding, :sample_rate]
  @derive {Inspect, only: [:model, :encoding, :sample_rate]}
  defstruct @enforce_keys ++ [speech_ref: nil, endpoint: @endpoint, languages: []]

  alias Vxpipe.CallEngine.Speech.{Models, Offering, Recognition}
  alias Vxpipe.Providers.Cartesia

  @default "ink-2"
  @preview "ink-preview"

  def offerings,
    do:
      Offering.direct(:stt, :cartesia, __MODULE__, [
        Offering.entry(@default, Models.Ink, :v2, true),
        Offering.entry(@preview, Models.Ink, :preview, false)
      ])

  def speech_protocol,
    do: %{
      capability: :stt,
      session: Cartesia.STTSession,
      auth: :api_key,
      input: Recognition,
      transport: {:wire, Cartesia.STTSocket},
      controls: [:finite_input, :eager_end, :resume],
      max_hints: 6,
      vad: true,
      boundary:
        {:direct, :cartesia, __MODULE__,
         [
           {@default, @default, Models.Ink, :v2},
           {@preview, @preview, Models.Ink, :preview}
         ]},
      provenance: :locally_measured,
      readiness: :provider_acknowledged,
      endpointing: :provider_semantic
    }

  def models, do: Offering.models(__MODULE__)
  def offering(options), do: Offering.for_options(__MODULE__, options, @default)

  def new(options) when is_list(options) do
    with true <- Keyword.keyword?(options),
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

  def settings(config) do
    base = [model: config.model, encoding: config.encoding, sample_rate: config.sample_rate]
    if config.languages == [], do: base, else: Keyword.put(base, :languages, config.languages)
  end

  def connection_options(%__MODULE__{} = config) do
    {:ok, offer} = offering(model: config.model)

    query =
      URI.encode_query(
        [model: offer.upstream, encoding: "pcm_s16le", sample_rate: config.sample_rate] ++
          Enum.map(config.languages, &{:language_hint, &1})
      )

    %{
      url: config.endpoint <> "?" <> query,
      headers: [
        {"authorization", "Bearer " <> config.api_key},
        {"cartesia-version", "2026-08-14"}
      ]
    }
  end

  def validate_audio(audio)
      when is_binary(audio) and byte_size(audio) in 1..32_000 and rem(byte_size(audio), 2) == 0,
      do: :ok

  def validate_audio(_audio), do: {:error, :invalid_audio}

  def decode(payload) when is_binary(payload) and byte_size(payload) <= 262_144 do
    case JSON.decode(payload) do
      {:ok, %{"type" => "error"}} ->
        {:error, :provider_failure}

      {:ok, %{"type" => type, "request_id" => request_id} = message} ->
        with {:ok, kind} <- Map.fetch(@types, type),
             true <- valid_id?(request_id),
             {:ok, text} <- transcript(kind, message) do
          {:ok, {kind, request_id, text}}
        else
          _invalid -> {:error, :invalid_message}
        end

      _invalid ->
        {:error, :invalid_message}
    end
  end

  def decode(_payload), do: {:error, :invalid_message}

  defp valid_id?(id), do: is_binary(id) and byte_size(id) in 1..256 and String.valid?(id)

  defp transcript(kind, message) when kind in [:transcript, :eager_turn_ended, :turn_ended] do
    case message do
      %{"transcript" => text} when is_binary(text) and byte_size(text) <= 65_536 ->
        if String.valid?(text), do: {:ok, text}, else: {:error, :invalid_message}

      _invalid ->
        {:error, :invalid_message}
    end
  end

  defp transcript(_kind, _message), do: {:ok, nil}
end
