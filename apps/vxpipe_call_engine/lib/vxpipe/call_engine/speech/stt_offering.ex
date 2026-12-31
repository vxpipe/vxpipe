defmodule Vxpipe.CallEngine.Speech.STTOffering do
  @moduledoc "One validated provider, recognition model and protocol combination."
  alias Vxpipe.CallEngine.Flow.CapabilitySelection

  alias Vxpipe.CallEngine.Speech.{
    ConversationLanguages,
    Descriptor,
    Model,
    Offerings,
    Recognition
  }

  @enforce_keys [
    :provider,
    :id,
    :model,
    :variant,
    :name,
    :default,
    :upstream,
    :protocol,
    :encodings,
    :controls,
    :max_hints,
    :vad
  ]
  defstruct @enforce_keys ++ [capability: :stt]

  def public_model(offer) do
    encoding = Atom.to_string(hd(offer.encodings))

    Model.new(offer.id, offer.name, offer.default)
    |> Map.put(:options, %{"encoding" => encoding, "sample_rate" => 16_000})
  end

  # A fixed language can be selected in a saved Flow even when the protocol
  # accepts no hints. A host that disables hints on a multilingual model
  # does not thereby declare a fixed language.
  def selection_languages(%{max_hints: 0, id: id} = offer, adapter) do
    with %{fixed_language: code} <- offer.model.variant(offer.variant),
         {^id, []} <- Offerings.recognition_id(adapter, id, [code]) do
      %{multiple: false, default: code, values: [code]}
    else
      _ -> nil
    end
  end

  def selection_languages(offer, _adapter), do: languages(offer)

  def languages(%{max_hints: 0}), do: nil

  def languages(offer) do
    field = %{
      multiple: offer.max_hints != 1,
      default: "automatic",
      values: offer.model.languages(offer.variant)
    }

    if offer.max_hints == :all, do: field, else: Map.put(field, :max_hints, offer.max_hints)
  end

  def hints(%{max_hints: 0}, _), do: []

  def hints(offer, preferences) do
    values = offer.model.languages(offer.variant)
    hints = ConversationLanguages.resolve_supported(preferences, values, true)
    if offer.max_hints == :all, do: hints, else: Enum.take(hints, offer.max_hints)
  end

  def valid_hints?(_, []), do: true

  def valid_hints?(offer, hints) when is_list(hints) do
    values = offer.model.languages(offer.variant)

    offer.max_hints != 0 and (offer.max_hints == :all or length(hints) <= offer.max_hints) and
      Enum.uniq(hints) == hints and
      Enum.all?(hints, &(&1 in values))
  end

  def valid_hints?(_, _), do: false

  def selection_options(offer, %CapabilitySelection{kind: :speech_to_text} = selection, hints)
      when map_size(selection.provider_options) == 0,
      do: selection_options(offer, selection.options, hints, selection.vad)

  def selection_options(_offer, _selection, _hints), do: {:error, :unsupported_capability}

  def selection_options(offer, input, languages, vad) do
    with true <- is_map(input) and Map.keys(input) -- ["encoding", "sample_rate"] == [],
         true <- Recognition.permits_vad?(offer.vad, vad),
         encoding when not is_nil(encoding) <-
           Enum.find(offer.encodings, &(Atom.to_string(&1) == input["encoding"])),
         options = [model: offer.id, encoding: encoding, sample_rate: input["sample_rate"]],
         options =
           if(languages == [],
             do: options,
             else: Keyword.put(options, :language_hints, languages)
           ),
         {:ok, _} <- configure(offer, options) do
      {:ok, options}
    else
      _ -> {:error, :unsupported_capability}
    end
  end

  def configure(offer, options) do
    with true <- Keyword.keyword?(options),
         true <- Enum.uniq(Keyword.keys(options)) == Keyword.keys(options),
         {:ok, opts} <-
           Keyword.validate(options, [:model, :encoding, :sample_rate, :language_hints]),
         true <- Keyword.get(opts, :model, offer.id) == offer.id,
         encoding <- Keyword.get(opts, :encoding),
         true <- encoding in offer.encodings,
         rate when is_integer(rate) and rate > 0 <- Keyword.get(opts, :sample_rate),
         true <- valid_hints?(offer, Keyword.get(opts, :language_hints, [])) do
      features = offer.protocol.features()

      Descriptor.new(
        kind: :stt,
        settings: Map.new(Keyword.put(opts, :model, offer.id)),
        format: format(encoding, rate),
        usage_identity: %{
          provider: offer.provider,
          model: offer.id,
          provenance: :provider_reported
        },
        readiness: features.readiness,
        endpointing: features.endpointing,
        turn_finalize?: :force_end_turn in offer.controls,
        finite_input?: :finite_input in offer.controls,
        speech_start?: true,
        eager_end?: :eager_end in offer.controls,
        resume?: :resume in offer.controls
      )
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  defp format(:linear16, rate),
    do: %{
      encoding: :linear16,
      container: :raw,
      sample_rate: rate,
      channels: 1,
      byte_order: :little,
      signed?: true
    }

  defp format(:opus, rate),
    do: %{encoding: :opus, container: :raw, sample_rate: rate, channels: 1}
end
