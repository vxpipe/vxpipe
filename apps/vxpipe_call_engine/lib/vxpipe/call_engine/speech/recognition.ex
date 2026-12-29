defmodule Vxpipe.CallEngine.Speech.Recognition do
  @moduledoc "Model and protocol limits for native recognition sessions."
  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.Speech.{ConversationLanguages, Descriptor, Model, Offering, STTProvider}

  @enforce_keys [:name, :languages, :max_hints, :controls]
  defstruct @enforce_keys ++
              [vad: true, preference: :standard, detected: [], numeric_rate?: false]

  @controls [:finite_input, :force_end_turn, :eager_end, :resume]
  @fields [:languages, :max_hints, :controls, :vad]
  @invalid {:error, :invalid_configuration}
  @format %{
    encoding: :linear16,
    container: :raw,
    sample_rate: 16_000,
    channels: 1,
    byte_order: :little,
    signed?: true
  }

  def selection_kind, do: :speech_to_text

  def protocol?(%{
        capability: :stt,
        session: session,
        auth: auth,
        transport: {:wire, wire},
        controls: controls,
        vad: vad,
        max_hints: max_hints,
        boundary: boundary,
        readiness: readiness,
        endpointing: endpointing
      }) do
    valid_auth?(auth) and Offering.wire?(session, wire) and
      is_boolean(vad) and allowed_hints?(max_hints, :all) and
      Offering.subset?(controls, @controls) and
      readiness in [:initialized, :provider_acknowledged] and
      endpointing in [:provider_semantic, :provider_gap, :local_gap, :inferred_gap] and
      valid_boundary?(boundary) and Offering.session?(session, STTProvider) and
      (:finite_input not in controls or function_exported?(session, :finish_input, 1)) and
      (:force_end_turn not in controls or function_exported?(session, :input_activity, 2))
  end

  def protocol?(_), do: false

  @doc false
  def valid_auth?(auth), do: auth in [:regional, :api_key]

  defp valid_boundary?({:direct, provider, protocol, entries}),
    do: is_atom(provider) and is_atom(protocol) and is_list(entries)

  defp valid_boundary?(boundary), do: boundary in [:forced, :independent_segments, :cumulative]

  # Existing cumulative sessions keep their exact released VAD choices. A
  # second host must establish a fresh reference or a verified forced split.
  def admitted?(%{rules: %{vad: false}}), do: true

  def admitted?(offer) do
    case offer.protocol.speech_protocol().boundary do
      {:direct, host, protocol, entries} ->
        host == offer.provider and protocol == offer.protocol and
          {offer.id, offer.upstream, offer.model, offer.variant} in entries

      boundary ->
        Vxpipe.CallEngine.Speech.STTOfferings.safe_vad?(
          true,
          boundary,
          :force_end_turn in offer.rules.controls
        )
    end
  end

  def compatible?(rules, protocol) do
    permits_vad?(protocol.vad, rules.vad) and
      allowed_hints?(rules.max_hints, protocol.max_hints) and
      Offering.subset?(rules.controls, protocol.controls)
  end

  @doc false
  def permits_vad?(allowed, requested),
    do: is_boolean(allowed) and is_boolean(requested) and (allowed or not requested)

  def narrow(rules, options) do
    with true <- Enum.all?(Keyword.keys(options), &(&1 in @fields)),
         result = struct!(rules, options),
         true <- Offering.subset?(result.languages, rules.languages),
         true <- Offering.subset?(result.controls, rules.controls),
         true <- allowed_hints?(result.max_hints, rules.max_hints),
         true <- permits_vad?(rules.vad, result.vad) do
      {:ok, result}
    else
      _ -> @invalid
    end
  end

  @doc false
  def allowed_hints?(:all, :all), do: true

  def allowed_hints?(limit, max),
    do: is_integer(limit) and limit >= 0 and (max == :all or (is_integer(max) and limit <= max))

  def public_model(offer), do: Model.new(offer.id, offer.rules.name, offer.default)

  def languages(%{max_hints: 0, detected: [_ | _] = codes}),
    do: %{multiple: false, default: "automatic", values: [], detected: codes}

  def languages(%{max_hints: 0}), do: nil

  def languages(rules) do
    field = %{multiple: rules.max_hints != 1, default: "automatic", values: rules.languages}
    if rules.max_hints in [:all, 1], do: field, else: Map.put(field, :max_hints, rules.max_hints)
  end

  def hints(%{max_hints: 0}, _), do: []

  def hints(rules, prefs) do
    codes =
      prefs
      |> Enum.map(&language(&1, rules.preference))
      |> ConversationLanguages.resolve_supported(rules.languages, true)

    if rules.max_hints == :all, do: codes, else: Enum.take(codes, rules.max_hints)
  end

  defp language(tag, :mandarin) do
    case String.downcase(tag) do
      "cmn" -> "zh"
      "cmn-" <> _ -> "zh"
      _ -> tag
    end
  end

  defp language(tag, :standard), do: tag

  def selection_options(offer, selection) do
    input = selection.options

    with true <- is_map(input) and Map.keys(input) -- ["sample_rate", "encoding"] == [],
         true <- permits_vad?(offer.rules.vad, selection.vad),
         options = [
           model: offer.id,
           languages: CapabilitySelection.languages(selection),
           sample_rate: Map.get(input, "sample_rate", 16_000),
           encoding: Map.get(input, "encoding", :linear16)
         ],
         {:ok, public} <- public_options(offer, options) do
      {:ok, offer.protocol.settings(public)}
    else
      _ -> {:error, :unsupported_capability}
    end
  end

  def public_options(offer, options) do
    with true <- Offering.keywords?(options),
         {:ok, opts} <-
           Keyword.validate(options,
             model: offer.id,
             sample_rate: 16_000,
             encoding: :linear16,
             languages: []
           ),
         true <-
           opts[:model] == offer.id and opts[:encoding] == :linear16 and
             valid_rate?(opts[:sample_rate], offer.rules),
         true <- Offering.subset?(opts[:languages], offer.rules.languages),
         true <- allowed_hints?(length(opts[:languages]), offer.rules.max_hints) do
      {:ok, Map.new(opts)}
    else
      _ -> @invalid
    end
  end

  defp valid_rate?(rate, %{numeric_rate?: true}), do: rate == 16_000
  defp valid_rate?(rate, _rules), do: rate === 16_000

  def configure(offer, options) do
    with {:ok, public} <- public_options(offer, options) do
      protocol = offer.protocol.speech_protocol()

      Descriptor.new(
        kind: :stt,
        settings: public,
        format: @format,
        usage_identity: %{
          provider: offer.provider,
          model: offer.id,
          provenance: :locally_measured
        },
        readiness: protocol.readiness,
        endpointing: protocol.endpointing,
        finite_input?: :finite_input in offer.rules.controls,
        speech_start?: true,
        eager_end?: :eager_end in offer.rules.controls,
        resume?: :resume in offer.rules.controls,
        speech_start_evidence: Map.get(protocol, :speech_start_evidence)
      )
    end
  end
end
