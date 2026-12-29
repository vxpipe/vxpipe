defmodule Vxpipe.CallEngine.Speech.TwoWay do
  @moduledoc """
  Two-way model limits, validated against the session that implements the selected
  offering. Public language defaults and omitted wire settings are distinct.
  """
  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.Speech.{ConversationLanguages, Model, ModelLanguages, Offering}
  alias Vxpipe.CallEngine.Speech.TwoWay.{Delegation, Profile}

  @enforce_keys [
    :name,
    :voice_default,
    :voice_source,
    :controls,
    :input_rate,
    :output_rate,
    :shape,
    :settlement,
    :timing,
    :reasoning
  ]
  defstruct @enforce_keys ++
              [
                languages: [],
                language_default: nil,
                language_required?: false,
                direct_language?: false,
                voice_names: [],
                backend_default: nil
              ]

  @fields [:languages, :voice_default, :controls, :backend_default]
  @invalid {:error, :invalid_configuration}

  def selection_kind, do: :speech_to_speech

  @doc false
  def descriptor_kind?(kind), do: kind == :sts

  @doc false
  def session_for?(%Offering{capability: :sts, session: expected}, requested),
    do: expected === requested

  def session_for?(_, _), do: false

  def protocol(session, voices) do
    %{
      capability: :sts,
      session: session,
      profile: session.profile(),
      transport: :session,
      auth: :api_key,
      voices: voices
    }
  end

  def protocol?(%{
        capability: :sts,
        session: session,
        profile: %Profile{} = profile,
        transport: :session,
        auth: :api_key,
        voices: voices
      }) do
    is_map(voices) and map_size(voices) > 0 and
      Enum.all?(voices, fn {_, catalog} ->
        Offering.implements?(catalog, filters: 0, list: 4, get: 4)
      end) and
      Profile.supported?(profile, session) and
      output?(profile.shape, profile.settlement, profile.barge_in, profile.hold)
  end

  def protocol?(_), do: false

  @doc false
  def output?(:turns, :generation_boundary, :room, :stop), do: true
  def output?(:turns, :transcript_end, :room, :stop), do: true
  def output?(:continuous, :transcript_end, :provider, :mute), do: true
  def output?(_, _, _, _), do: false

  @doc false
  def same_mode?(model, protocol), do: model === protocol

  def compatible?(rules, %{profile: profile, voices: voices}) do
    same_mode?(mode(rules), mode(profile)) and
      Profile.valid?(profile) and
      same_mode?({rules.input_rate, rules.output_rate}, {profile.input_rate, profile.output_rate}) and
      Offering.subset?(rules.controls, profile.controls) and
      Map.has_key?(voices, rules.voice_source)
  end

  defp mode(profile), do: {profile.shape, profile.timing, profile.reasoning, profile.settlement}

  def admitted?(offer),
    do:
      offer.session.profile().protocol == offer.protocol and
        Offering.implements?(offer.protocol, public_settings: 2, activate: 3, validate: 1)

  def narrow(rules, options, entry) do
    with true <- Enum.all?(Keyword.keys(options), &(&1 in @fields)),
         result = struct!(rules, options),
         true <- Offering.subset?(result.languages, rules.languages),
         true <- valid_language_default?(result),
         true <- is_boolean(result.direct_language?),
         true <-
           not result.direct_language? or Offering.implements?(entry.model, valid_language?: 2),
         true <- Delegation.valid?(result, entry),
         true <-
           Offering.subset?(result.controls, rules.controls) and "provider" in result.controls,
         true <- Offering.implements?(entry.model, valid_voice?: 2),
         true <- entry.model.valid_voice?(entry.variant, result.voice_default) do
      # A host language restriction also applies to direct session constructors.
      if result.languages == rules.languages,
        do: {:ok, result},
        else: {:ok, %{result | direct_language?: false}}
    else
      _ -> @invalid
    end
  end

  defp valid_language_default?(%{language_default: nil, languages: []}), do: true
  defp valid_language_default?(rules), do: rules.language_default in rules.languages

  def voice_catalog(offer),
    do: Map.fetch!(offer.protocol.speech_protocol().voices, offer.rules.voice_source)

  def accepts_notices?(offer), do: Profile.supports?(offer.session.profile(), :private_notice)

  def audio_only_opening?(session) do
    Offering.implements?(session, profile: 0) and
      Profile.supports?(session.profile(), :audio_only_opening)
  end

  def public_model(offer),
    do:
      Model.new(
        offer.id,
        offer.rules.name,
        offer.default,
        Model.free_voice(offer.rules.voice_default)
      )

  def languages(%{language_default: nil}), do: nil

  def languages(rules),
    do: %{multiple: false, default: rules.language_default, values: rules.languages}

  def hints(rules, preferences),
    do: ConversationLanguages.resolve_supported(preferences, rules.languages, false)

  def selection_options(%{rules: %{reasoning: :delegated}} = offer, %{vad: false} = selection),
    do: Delegation.selection_options(offer, selection)

  def selection_options(offer, %{vad: false} = selection) do
    with {:ok, options} <- Offering.normalize(selection.options, [:voice, :turn_control]),
         {:ok, language} <-
           selected_language(CapabilitySelection.languages(selection), offer.rules),
         {:ok, public} <- validate(offer, language ++ [model: offer.id] ++ options) do
      {:ok,
       language ++ [model: public.model, voice: public.voice, turn_control: public.turn_control]}
    else
      _ -> {:error, :unsupported_capability}
    end
  end

  def selection_options(_, _), do: {:error, :unsupported_capability}

  defp selected_language([], _), do: {:ok, []}

  defp selected_language([code], rules) when is_binary(code) do
    if code in rules.languages, do: {:ok, [language: code]}, else: @invalid
  end

  defp selected_language(_, _), do: @invalid

  def validate(%{rules: %{reasoning: :delegated}} = offer, options),
    do: Delegation.validate(offer, options)

  def validate(offer, options) do
    rules = offer.rules
    language = if rules.language_required?, do: rules.language_default

    with true <- Offering.keywords?(options),
         {:ok, opts} <-
           Keyword.validate(options,
             model: offer.id,
             voice: rules.voice_default,
             turn_control: "provider",
             language: language
           ),
         true <- opts[:model] == offer.id and opts[:turn_control] in rules.controls,
         true <- offer.model.valid_voice?(offer.variant, opts[:voice]),
         true <- valid_language?(offer, opts[:language]) do
      public =
        Map.new(Keyword.delete(opts, :language)) |> ModelLanguages.put(:language, opts[:language])

      {:ok, offer.protocol.public_settings(offer, public)}
    else
      _ -> @invalid
    end
  end

  defp valid_language?(%{rules: rules}, nil), do: not rules.language_required?

  defp valid_language?(%{rules: %{direct_language?: true}} = offer, code),
    do: offer.model.valid_language?(offer.variant, code)

  defp valid_language?(%{rules: rules}, code), do: code in rules.languages

  def configure(offer, options) do
    with true <- Offering.keywords?(options),
         {:ok, response_start?, options} <-
           response_mode(offer.session.profile().response_start, options),
         {:ok, public} <- validate(offer, options) do
      Profile.describe(offer, public, response_start?)
    else
      _ -> @invalid
    end
  end

  defp response_mode(:required, options), do: {:ok, true, options}

  defp response_mode(:optional, options) do
    {mode, options} = Keyword.pop(options, :response_start?, false)
    if is_boolean(mode), do: {:ok, mode, options}, else: @invalid
  end
end
