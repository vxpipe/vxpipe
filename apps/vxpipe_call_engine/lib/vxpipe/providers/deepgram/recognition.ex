defmodule Vxpipe.Providers.Deepgram.Recognition do
  @moduledoc "Direct Deepgram speech recognition offerings and historical Flow selection rules."
  alias Vxpipe.CallEngine.Speech.{Models, Protocols, STTOffering, STTOfferings}

  @english "flux-general-en"
  @multi "flux-general-multi"
  @limits %{
    provider: :deepgram,
    protocols: [Protocols.Flux],
    encodings: [:linear16, :opus],
    controls: [:force_end_turn, :eager_end, :resume],
    max_hints: :all,
    vad: true
  }
  @defaults [
    protocol: Protocols.Flux,
    encodings: @limits.encodings,
    controls: @limits.controls,
    max_hints: 0,
    vad: true
  ]
  @models [
    %{
      id: @english,
      model: Models.Flux,
      variant: :english,
      upstream: @english,
      default: false,
      settings: []
    },
    %{
      id: @multi,
      model: Models.Flux,
      variant: :multi,
      upstream: @multi,
      default: true,
      settings: [max_hints: :all]
    }
  ]

  def offerings, do: STTOfferings.new(@limits, @defaults, @models)

  def models do
    {:ok, catalog} = offerings()
    STTOfferings.models(catalog)
  end

  def pinned_model("flux"), do: @multi
  def pinned_model(model), do: model

  def wire_model(opts), do: pinned_model(Keyword.get(opts, :model, @english))

  def offering(model) do
    with {:ok, catalog} <- offerings(),
         do: STTOfferings.fetch(catalog, :stt, "deepgram", pinned_model(model))
  end

  # A saved per-model English preference predates call-wide pinning.
  def selection(model, ["en"]) when model in ["flux", @english], do: {@english, []}
  def selection(model, languages), do: {pinned_model(model), languages}

  def language_field(@english),
    do: %{multiple: false, default: "en", values: Models.Flux.languages(:english)}

  def language_field(model) do
    case offering(model) do
      {:ok, offer} -> STTOffering.languages(offer)
      _ -> nil
    end
  end

  def configure(opts) do
    with true <- Keyword.keyword?(opts),
         true <- length(Keyword.get_values(opts, :model)) <= 1,
         {:ok, offer} <- offering(wire_model(opts)) do
      STTOffering.configure(offer, Keyword.put(opts, :model, offer.id))
    else
      _ -> {:error, :invalid_configuration}
    end
  end
end
