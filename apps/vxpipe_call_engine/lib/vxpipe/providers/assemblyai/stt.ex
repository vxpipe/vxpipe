defmodule Vxpipe.Providers.AssemblyAI.STT do
  @moduledoc false
  alias Vxpipe.CallEngine.Speech.{ModelLanguages, Models, Offering, Recognition}
  alias Vxpipe.Providers.AssemblyAI

  @default "assemblyai-stt-3-7-realtime-agent"

  def offerings,
    do:
      Offering.direct(:stt, :assemblyai, __MODULE__, [
        Offering.entry(@default, Models.AssemblyAIRealtimeAgent, :v3_7, true)
      ])

  def speech_protocol,
    do: %{
      capability: :stt,
      session: AssemblyAI.STTSession,
      auth: :optional_region,
      transport: {:wire, AssemblyAI.STTSocket},
      input: Models.AssemblyAIRealtimeAgent,
      controls: [:finite_input, :force_end_turn],
      max_hints: :all,
      vad: true,
      boundary: :forced,
      provenance: :locally_measured,
      readiness: :provider_acknowledged,
      endpointing: :provider_semantic
    }

  def models, do: Offering.models(__MODULE__)
  def offering(options), do: Offering.for_options(__MODULE__, options, @default)

  @derive {Inspect, only: [:model, :sample_rate, :mode]}
  defstruct [
    :speech_ref,
    :api_key,
    :endpoint,
    model: @default,
    sample_rate: 16_000,
    encoding: :linear16,
    language_codes: [],
    mode: :automatic
  ]

  def settings(config),
    do:
      config
      |> Map.take([:model, :encoding, :sample_rate, :language_codes, :mode])
      |> Map.to_list()

  def new(options), do: AssemblyAI.Connection.new(__MODULE__, :stt, options)

  def public_options(options) do
    with {:ok, offer} <- offering(options), do: Recognition.validate(offer, options)
  end

  def connection_options(config) do
    {:ok, offer} = offering(model: config.model)

    query = %{
      speech_model: offer.upstream,
      sample_rate: config.sample_rate,
      encoding: "pcm_s16le"
    }

    query = if config.mode == :manual, do: Map.put(query, :mode, "manual"), else: query
    hints = if config.language_codes != [], do: JSON.encode!(config.language_codes)

    AssemblyAI.Connection.websocket(
      config.endpoint,
      ModelLanguages.put(query, :language_codes, hints),
      config.api_key
    )
  end
end
