defmodule Vxpipe.CallEngine.Speech.Synthesis do
  @moduledoc """
  Public synthesis choices and the operations an installed TTS protocol must
  supply. A host may narrow the model's rates, languages and voice choices.
  Credentials and request execution stay in the selected protocol.
  """

  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.Speech.{ConversationLanguages, Descriptor, LocalBinding, Model}

  alias Vxpipe.CallEngine.Speech.{
    ContextTTSProvider,
    Offering,
    PersistentTTSProvider,
    RequestTTSProvider,
    TTSProvider
  }

  @enforce_keys [:name, :voice_default, :sample_rate, :sample_rates, :timing]
  defstruct @enforce_keys ++
              [
                voice_parameter: :voice,
                voice_required?: false,
                voice_names: [],
                named_only: false,
                languages: [],
                language_default: nil,
                language_required?: false,
                input_text_fallback?: false,
                preference: nil,
                rate_option?: false,
                input: __MODULE__
              ]

  @invalid {:error, :invalid_configuration}
  @fields [
    :voice_default,
    :named_only,
    :sample_rates,
    :sample_rate,
    :languages,
    :language_default
  ]

  def selection_kind, do: :text_to_speech

  def request_protocol(session, driver, cache, limits) do
    Map.merge(profile(session, cache, limits), %{
      transport: {:request, driver},
      completion: :response_end,
      timing: Keyword.get(limits, :timing, :untimed_socket),
      interruption: :cancel,
      readiness: :initialized
    })
  end

  def context_protocol(session, cache, limits),
    do: Map.merge(profile(session, cache, limits), session.stream())

  def persistent_protocol(session, cache, limits),
    do:
      profile(session, cache, limits)
      |> Map.put(:provenance, :provider_reported)
      |> Map.merge(session.stream())

  defp profile(session, cache, limits) do
    %{
      capability: :tts,
      session: session,
      input: Keyword.get(limits, :input, __MODULE__),
      auth: Keyword.get(limits, :auth, :api_key),
      provenance: :locally_measured,
      cache: cache,
      sample_rates: Keyword.fetch!(limits, :sample_rates),
      language_source: Keyword.fetch!(limits, :language_source),
      named_only: Keyword.fetch!(limits, :named_only),
      voice_catalog: Keyword.fetch!(limits, :voice_catalog)
    }
  end

  def protocol?(
        %{
          capability: :tts,
          session: session,
          input: input,
          cache: {tag, version},
          sample_rates: rates,
          language_source: source,
          named_only: named,
          voice_catalog: voices
        } = protocol
      ) do
    Offering.session?(session, TTSProvider) and
      Offering.implements?(input, selection: 2, public_options: 2) and
      is_boolean(named) and voice_catalog?(voices, named) and
      Descriptor.valid_label?(tag) and is_integer(version) and version > 0 and
      Offering.valid_rates?(rates) and source in [:parameter, :input_text, :voice, :none] and
      transport?(protocol)
  end

  def protocol?(_), do: false

  @doc false
  def finite_voices?(named, nonempty), do: named and nonempty

  defp voice_catalog?(:none, named), do: not named
  defp voice_catalog?(:finite, named), do: named
  defp voice_catalog?(catalog, _), do: Offering.implements?(catalog, filters: 0, list: 4, get: 4)

  @doc false
  def local_stream?(completion, timing, interruption, readiness),
    do:
      completion == :encoded and timing == :untimed_control and interruption == :cancel and
        readiness == :initialized

  defp transport?(%{
         transport: :local,
         auth: %LocalBinding{},
         provenance: :locally_measured,
         completion: completion,
         timing: timing,
         interruption: interruption,
         readiness: readiness,
         voice_catalog: :none,
         language_source: :none
       }),
       do: local_stream?(completion, timing, interruption, readiness)

  defp transport?(%{
         transport: {:request, driver},
         provenance: :locally_measured,
         readiness: :initialized,
         auth: auth,
         session: session,
         completion: completion,
         timing: timing,
         interruption: interruption
       }) do
    Offering.session?(session, RequestTTSProvider) and auth in [:api_key, :optional_region] and
      Offering.implements?(driver, accepts?: 1, run: 3, timing: 0) and
      request_timing?(timing, driver.timing()) and request?(completion, timing, interruption)
  end

  defp transport?(%{provenance: :locally_measured} = protocol),
    do: ContextTTSProvider.protocol?(protocol)

  defp transport?(protocol), do: PersistentTTSProvider.protocol?(protocol)

  def transport(offer, options) do
    case offer.protocol.speech_protocol().transport do
      :local -> Keyword.validate(options, [])
      {:request, _} -> RequestTTSProvider.transport(offer, options)
      {:context, _} -> ContextTTSProvider.transport(offer, options)
      {:persistent, _} -> PersistentTTSProvider.transport(offer, options)
    end
  end

  @doc false
  def request?(completion, timing, interruption),
    do:
      completion == :response_end and
        timing in [:untimed_socket, :untimed_control, :word, :estimated_word] and
        interruption == :cancel

  @doc false
  def request_timing?(declared, measured),
    do:
      declared in [:untimed_socket, :untimed_control, :word, :estimated_word] and
        declared == measured

  @doc false
  def voice_policy?(required, requested),
    do: is_boolean(required) and is_boolean(requested) and (not required or requested)

  @doc false
  def language_source?(source, required, listed) do
    case source do
      :parameter -> not required or listed
      :input_text -> not required
      :voice -> listed and not required
      :none -> not required and not listed
      _ -> false
    end
  end

  def compatible?(rules, protocol) do
    rules.input == protocol.input and rules.timing == protocol.timing and
      is_nil(rules.voice_parameter) == (protocol.voice_catalog == :none) and
      language_source?(protocol.language_source, rules.language_required?, rules.languages != []) and
      voice_policy?(protocol.named_only, rules.named_only) and
      Offering.subset?(rules.sample_rates, protocol.sample_rates)
  end

  def narrow(rules, options, entry) do
    with true <- Enum.all?(Keyword.keys(options), &(&1 in @fields)),
         result = struct!(rules, options),
         true <- Offering.valid_rates?(result.sample_rates),
         true <- Offering.subset?(result.sample_rates, rules.sample_rates),
         true <- result.sample_rate in result.sample_rates,
         true <- Offering.subset?(result.languages, rules.languages),
         true <- language_default?(result, rules),
         true <- voice_policy?(rules.named_only, result.named_only),
         true <- valid_default?(entry, rules),
         true <- valid_default?(entry, result) do
      {:ok, result}
    else
      _ -> @invalid
    end
  end

  defp language_default?(%{language_required?: true} = result, rules),
    do:
      result.language_default == rules.language_default and
        result.language_default in result.languages

  defp language_default?(%{language_default: value, languages: choices}, %{
         language_default: value,
         languages: original
       }),
       do: value not in original or value in choices

  defp language_default?(%{language_default: "input_text", languages: languages}, rules),
    do: input_text_fallback?(rules.input_text_fallback?, languages != [])

  defp language_default?(_, _), do: false

  @doc false
  def input_text_fallback?(allowed, listed), do: allowed == true and not listed

  defp valid_default?(_, %{voice_parameter: nil} = rules),
    do:
      is_nil(rules.voice_default) and rules.voice_names == [] and not rules.named_only and
        not rules.voice_required?

  defp valid_default?(entry, rules) do
    Offering.implements?(entry.model, valid_voice?: 2) and
      valid_voice?(Map.put(entry, :rules, rules), rules.voice_default)
  end

  def admitted?(offer) do
    matcher = offer.rules.preference
    profile = offer.protocol.speech_protocol()

    (profile.auth != :origin or Offering.implements?(offer.protocol, cache_scope: 1)) and
      admitted_voices?(offer, profile.voice_catalog) and
      (is_nil(matcher) or Offering.implements?(matcher, hints: 2) or
         Offering.implements?(matcher, hints: 3)) and
      case profile.transport do
        :local ->
          true

        {:request, driver} ->
          RequestTTSProvider.driver?(offer.protocol, driver, offer.rules.timing)

        {:context, _} ->
          profile.protocol == offer.protocol

        {:persistent, _} ->
          PersistentTTSProvider.admitted?(offer, profile)
      end
  end

  defp admitted_voices?(offer, :finite),
    do:
      finite_voices?(offer.rules.named_only, offer.rules.voice_names != []) and
        Offering.implements?(offer.model, voice_label: 1) and
        Enum.all?(offer.rules.voice_names, &valid_voice?(offer, &1))

  defp admitted_voices?(_, _), do: true

  defp valid_voice?(offer, voice) do
    offer.model.valid_voice?(offer.variant, voice) and
      (not offer.rules.named_only or voice in offer.rules.voice_names)
  end

  def public_model(offer) do
    catalog = offer.protocol.speech_protocol().voice_catalog
    Model.new(offer.id, offer.rules.name, offer.default, picker(offer, catalog))
  end

  defp picker(_, :none), do: nil

  defp picker(%{rules: rules, model: model}, :finite) do
    values =
      for id <- rules.voice_names,
          do: %{id: id, name: model.voice_label(id), default: id == rules.voice_default}

    %{type: :list, parameter: Atom.to_string(rules.voice_parameter), values: values}
  end

  defp picker(%{rules: rules}, _),
    do: Model.free_voice(rules.voice_default, Atom.to_string(rules.voice_parameter))

  def languages(%{language_default: nil}), do: nil

  def languages(rules),
    do: %{multiple: false, default: rules.language_default, values: rules.languages}

  def hints(rules, preferences), do: hints(rules, preferences, %{})

  def hints(rules, preferences, options) do
    matcher = rules.preference

    matches =
      cond do
        is_nil(matcher) ->
          ConversationLanguages.resolve_supported(preferences, rules.languages, false)

        function_exported?(matcher, :hints, 3) ->
          voice = Map.get(options, Atom.to_string(rules.voice_parameter), rules.voice_default)
          matcher.hints(preferences, rules.languages, voice)

        true ->
          matcher.hints(preferences, rules.languages)
      end

    case matches do
      [] when rules.language_required? -> [rules.language_default]
      _ -> matches
    end
  end

  def wire_model?(offer, id) do
    match?(%{usage_label: :wire_model}, offer.protocol.speech_protocol()) and
      offer.protocol.wire_model?(offer, id)
  end

  def selection_options(offer, %{vad: false} = selection) do
    case offer.protocol.speech_protocol() do
      %{usage_label: :wire_model} -> offer.protocol.selection_options(offer, selection)
      _ -> standard_options(offer, selection)
    end
  end

  def selection_options(_, _), do: {:error, :unsupported_capability}

  defp standard_options(offer, selection) do
    with {:ok, input} <- offer.rules.input.selection(offer, selection),
         {:ok, public} <- validate(offer, input) do
      settings = offer.protocol.settings(public)

      {:ok,
       if(Keyword.has_key?(input, :language),
         do: settings,
         else: Keyword.delete(settings, :language)
       )}
    else
      _ -> {:error, :unsupported_capability}
    end
  end

  def selection(offer, selection) do
    rules = offer.rules
    fields = [rules.voice_parameter] ++ if(rules.rate_option?, do: [:sample_rate], else: [])

    with {:ok, options} <- Offering.normalize(selection.options, fields),
         {:ok, language} <- selected_language(rules, CapabilitySelection.languages(selection)) do
      # Text-driven protocols accept a catalog language but have no wire field.
      wire = if language_parameter?(offer), do: language, else: []
      {:ok, [model: offer.id] ++ wire ++ options}
    end
  end

  defp language_parameter?(offer),
    do: offer.protocol.speech_protocol().language_source == :parameter

  defp selected_language(_, []), do: {:ok, []}

  defp selected_language(rules, [code]) do
    if code in rules.languages, do: {:ok, [language: code]}, else: @invalid
  end

  defp selected_language(_, _), do: @invalid

  def validate(offer, options) do
    with true <- Offering.keywords?(options),
         {:ok, public} <- offer.rules.input.public_options(offer, options),
         true <- public.model == offer.id and public.sample_rate in offer.rules.sample_rates,
         true <- valid_selected_voice?(offer, public) do
      {:ok, public}
    else
      _ -> @invalid
    end
  end

  defp valid_selected_voice?(%{rules: %{voice_parameter: nil}}, public),
    do: not Map.has_key?(public, :voice) and not Map.has_key?(public, :speaker)

  defp valid_selected_voice?(offer, public),
    do: valid_voice?(offer, Map.fetch!(public, offer.rules.voice_parameter))

  def public_options(offer, options) do
    rules = offer.rules
    voice = rules.voice_parameter
    default_voice = if rules.voice_required?, do: nil, else: rules.voice_default
    defaults = [model: offer.id] ++ [{voice, default_voice}]
    rates = if rules.rate_option?, do: [sample_rate: rules.sample_rate], else: []
    default = if rules.language_required?, do: rules.language_default
    languages = if language_parameter?(offer), do: [language: default], else: []

    with {:ok, options} <- Keyword.validate(options, defaults ++ rates ++ languages),
         {code, options} = Keyword.pop(options, :language),
         true <- language?(rules.language_required?, code, code in rules.languages) do
      public = Map.put_new(Map.new(options), :sample_rate, rules.sample_rate)
      {:ok, if(is_nil(code), do: public, else: Map.put(public, :language, code))}
    else
      _ -> @invalid
    end
  end

  @doc false
  def language?(required, code, listed),
    do: if(is_nil(code), do: not required, else: listed)

  def voice_settings(config) do
    language = Vxpipe.CallEngine.Speech.ModelLanguages.option(Map.get(config, :language))
    language ++ voice_and_rate(config)
  end

  # Revalidating a private config must preserve an invalid nil on the wire.
  # Only an omitted public choice can receive the model's language default.
  def required_voice_settings(config), do: [language: config.language] ++ voice_and_rate(config)

  defp voice_and_rate(config),
    do: [model: config.model, voice: config.voice, sample_rate: config.sample_rate]

  def configure(offer, options) do
    with {:ok, public} <- validate(offer, options), do: describe(offer, public)
  end

  def usage_model(offer, model) do
    case offer.protocol.speech_protocol() do
      %{usage_label: :wire_model} -> model
      %{transport: {:persistent, _}, usage_label: label} -> label
      _ -> LocalBinding.usage_model(offer)
    end
  end

  def describe(offer, public), do: describe(offer, public, public)

  def describe(offer, public, settings) do
    protocol = offer.protocol.speech_protocol()
    {tag, version} = protocol.cache

    Descriptor.new(
      kind: :tts,
      settings: settings,
      format: %{
        encoding: :linear16,
        container: :raw,
        channels: 1,
        byte_order: :little,
        signed?: true,
        sample_rate: public.sample_rate
      },
      usage_identity: %{
        provider: offer.provider,
        model: usage_model(offer, public.model),
        provenance: protocol.provenance
      },
      readiness: protocol.readiness,
      endpointing: :none,
      cache_identity: :crypto.hash(:sha256, :erlang.term_to_binary({tag, version, settings}))
    )
  end
end
