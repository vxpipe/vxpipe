defmodule Vxpipe.CallEngine.Speech.Recognition do
  @moduledoc "Model and protocol limits for native recognition sessions."
  alias Vxpipe.CallEngine.Flow.CapabilitySelection

  alias Vxpipe.CallEngine.Speech.{
    ConversationLanguages,
    Descriptor,
    LocalBinding,
    Model,
    Offering,
    STTProvider
  }

  @enforce_keys [:name, :languages, :max_hints, :controls]
  defstruct @enforce_keys ++
              [
                vad: true,
                preference: :standard,
                detected: [],
                numeric_rate?: false,
                sample_rates: [16_000],
                aliases: [],
                input: __MODULE__,
                language_option: nil
              ]

  @controls [:finite_input, :force_end_turn, :frame_input, :eager_end, :resume]
  @fields [:languages, :max_hints, :controls, :vad, :sample_rates]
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

  def protocol?(
        %{
          capability: :stt,
          session: session,
          auth: auth,
          input: input,
          transport: transport,
          controls: controls,
          vad: vad,
          max_hints: max_hints,
          boundary: boundary,
          provenance: provenance,
          readiness: readiness,
          endpointing: endpointing
        } = profile
      ) do
    valid_wait?(Map.get(profile, :final_wait_ms)) and valid_provenance?(provenance) and
      valid_transport?(auth, session, transport) and
      Offering.valid_rates?(Map.get(profile, :sample_rates, [16_000])) and
      Offering.implements?(input, selection: 2, public_options: 2) and
      is_boolean(vad) and allowed_hints?(max_hints, :all) and
      Offering.subset?(controls, @controls) and
      readiness in [:initialized, :provider_acknowledged] and
      endpointing in [:provider_semantic, :provider_gap, :local_gap, :inferred_gap] and
      valid_boundary?(boundary) and Offering.session?(session, STTProvider) and
      (:frame_input not in controls or function_exported?(session, :push_frame, 2)) and
      (:finite_input not in controls or function_exported?(session, :finish_input, 1)) and
      (:force_end_turn not in controls or function_exported?(session, :input_activity, 2))
  end

  def protocol?(_), do: false

  defp valid_transport?(%LocalBinding{}, _session, :local), do: true

  defp valid_transport?(auth, session, {:wire, wire}),
    do: valid_auth?(auth) and Offering.wire?(session, wire)

  defp valid_transport?(_, _, _), do: false

  @doc false
  def valid_wait?(nil), do: true
  def valid_wait?(ms), do: is_integer(ms) and ms in 1..10_000

  @doc false
  def valid_provenance?(source), do: source in [:locally_measured, :provider_reported]

  @doc false
  def valid_auth?(auth), do: auth in [:regional, :optional_region, :api_key, :origin]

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
    rates = Map.get(protocol, :sample_rates, [16_000])

    same_input?(rules.input, protocol.input) and
      permits_vad?(protocol.vad, rules.vad) and
      allowed_hints?(rules.max_hints, protocol.max_hints) and
      Offering.valid_rates?(rates) and Offering.subset?(rules.sample_rates, rates) and
      Offering.subset?(rules.controls, protocol.controls)
  end

  # Narrowing commands does not change the settings accepted by a protocol.
  @doc false
  def same_input?(model, protocol), do: model == protocol

  @doc false
  def permits_vad?(allowed, requested),
    do: is_boolean(allowed) and is_boolean(requested) and (allowed or not requested)

  def narrow(rules, options, _entry \\ nil) do
    with true <- Enum.all?(Keyword.keys(options), &(&1 in @fields)),
         result = struct!(rules, options),
         true <- Offering.subset?(result.languages, rules.languages),
         true <- Offering.subset?(result.controls, rules.controls),
         true <-
           Offering.valid_rates?(result.sample_rates) and
             Offering.subset?(result.sample_rates, rules.sample_rates),
         true <- allowed_hints?(result.max_hints, rules.max_hints),
         true <- permits_vad?(rules.vad, result.vad) do
      aliases = if result.languages == rules.languages, do: rules.aliases, else: []
      {:ok, %{result | aliases: aliases}}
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

  def languages(%{max_hints: 0, detected: :automatic}),
    do: %{multiple: false, default: "automatic", values: []}

  def languages(%{max_hints: 0}), do: nil

  def languages(rules) do
    field = %{multiple: rules.max_hints != 1, default: "automatic", values: rules.languages}
    if rules.max_hints in [:all, 1], do: field, else: Map.put(field, :max_hints, rules.max_hints)
  end

  def hints(%{max_hints: 0}, _), do: []

  def hints(%{preference: :india, languages: locales}, prefs) do
    Enum.find_value(prefs, [], fn tag ->
      Enum.find_value(locales, fn locale ->
        if tag == locale or tag <> "-IN" == locale, do: [locale]
      end)
    end)
  end

  def hints(rules, prefs) do
    codes =
      prefs
      |> Enum.map(&language(&1, rules.preference))
      |> ConversationLanguages.resolve_supported(rules.languages, true)

    if rules.max_hints == :all, do: codes, else: Enum.take(codes, rules.max_hints)
  end

  # These recognizers use zh for Mandarin and a separate yue code for Cantonese.
  defp language(tag, :mandarin) do
    case String.downcase(tag) do
      "cmn" -> "zh"
      "cmn-" <> _ -> "zh"
      _ -> tag
    end
  end

  defp language(tag, :standard), do: tag

  def valid_hints?(rules, hints) do
    Offering.subset?(hints, rules.languages ++ rules.aliases) and
      allowed_hints?(length(hints), rules.max_hints)
  end

  def selection_options(offer, selection) do
    with true <- is_map(selection.options) and permits_vad?(offer.rules.vad, selection.vad),
         {:ok, options} <- offer.rules.input.selection(offer, selection),
         {:ok, public} <- validate(offer, options) do
      {:ok, offer.protocol.settings(public)}
    else
      _ -> {:error, :unsupported_capability}
    end
  end

  def selection(offer, selection) do
    input = selection.options

    if Map.keys(input) -- ["sample_rate", "encoding"] == [] do
      {:ok,
       [
         model: offer.id,
         languages: CapabilitySelection.languages(selection),
         sample_rate: Map.get(input, "sample_rate", 16_000),
         encoding: Map.get(input, "encoding", :linear16)
       ]}
    else
      @invalid
    end
  end

  def validate(offer, options) do
    with true <- Offering.keywords?(options),
         {:ok, public} <- offer.rules.input.public_options(offer, options),
         true <-
           public.model == offer.id and public.encoding == :linear16 and
             valid_rate?(public.sample_rate, offer.rules) do
      {:ok, public}
    else
      _ -> @invalid
    end
  end

  def public_options(offer, options) do
    with {:ok, opts} <-
           Keyword.validate(options,
             model: offer.id,
             sample_rate: 16_000,
             encoding: :linear16,
             languages: []
           ),
         true <- valid_hints?(offer.rules, opts[:languages]) do
      {:ok, Map.new(opts)}
    else
      _ -> @invalid
    end
  end

  defp valid_rate?(rate, %{numeric_rate?: true} = rules),
    do: Enum.any?(rules.sample_rates, &(&1 == rate))

  defp valid_rate?(rate, rules), do: rate in rules.sample_rates

  def configure(offer, options) do
    with {:ok, public} <- validate(offer, options), do: describe(offer, public)
  end

  def describe(offer, public, overrides \\ []) do
    protocol = offer.protocol.speech_protocol()
    controls = offer.rules.controls -- Keyword.get(overrides, :without, [])

    Descriptor.new(
      kind: :stt,
      settings: Keyword.get(overrides, :settings, public),
      format: %{@format | sample_rate: trunc(public.sample_rate)},
      usage_identity: %{
        provider: offer.provider,
        model: LocalBinding.usage_model(offer),
        provenance: protocol.provenance
      },
      readiness: protocol.readiness,
      endpointing: Keyword.get(overrides, :endpointing, protocol.endpointing),
      frame_input?: :frame_input in controls,
      turn_finalize?: :force_end_turn in controls,
      finite_input?: :finite_input in controls,
      speech_start?: true,
      eager_end?: :eager_end in controls,
      resume?: :resume in controls,
      speech_start_evidence:
        Keyword.get(overrides, :speech_start_evidence, Map.get(protocol, :speech_start_evidence))
    )
  end
end
