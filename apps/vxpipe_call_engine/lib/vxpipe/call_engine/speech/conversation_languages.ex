defmodule Vxpipe.CallEngine.Speech.ConversationLanguages do
  @moduledoc "Validates call-wide language preferences and pins supported hints into the resolved speech selections."

  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.ResolvedCallPlan
  alias Vxpipe.CallEngine.Speech.ModelLanguages
  alias Vxpipe.CallEngine.Speech.{Offering, Offerings, STTOffering}

  @external_resource Path.expand("../../../../priv/conversation_languages.json", __DIR__)
  @tags @external_resource |> File.read!() |> JSON.decode!()
  @allowed MapSet.new(@tags)
  @speech_kinds %{
    speech_to_text: :stt,
    speech_to_speech: :sts,
    text_to_speech: :tts
  }

  def supported_tags, do: @tags

  def validate(values) when is_list(values) and length(values) <= length(@tags) do
    if Enum.all?(values, &MapSet.member?(@allowed, &1)) and Enum.uniq(values) == values,
      do: {:ok, values},
      else: :error
  end

  def validate(_), do: :error

  def pin(plan, nil), do: plan

  def pin(%ResolvedCallPlan{} = plan, preferences) do
    # Entry's opening voice resolves through the participant loop exactly once,
    # like every other participant voice. There is no separate opening step.
    participants =
      Map.new(plan.participants, fn {key, participant} ->
        capabilities =
          Enum.reduce(@speech_kinds, participant.capabilities, fn {field, kind}, acc ->
            Map.update!(acc, field, &pin_selection(&1, kind, preferences))
          end)

        {key, %{participant | capabilities: capabilities}}
      end)

    %{plan | participants: participants}
  end

  defp pin_selection(nil, _, _), do: nil

  defp pin_selection(%CapabilitySelection{} = selection, kind, preferences) do
    model = pinned_model(kind, selection.provider, selection.model)

    options =
      case ModelLanguages.language_option(kind, selection.provider, model) do
        nil -> selection.options
        key -> Map.delete(selection.options, key)
      end

    languages = resolve_selection(preferences, kind, selection.provider, model, options)

    selection
    |> Map.put(:languages, languages)
    |> Map.put(:model, model)
    |> Map.put(:options, options)
  end

  # Call-wide preferences pin the model before filtering the languages.
  defp pinned_model(:stt, provider, model) do
    case Offerings.for_selection(:stt, provider, model) do
      {:ok, offer} -> offer.id
      _ -> model
    end
  end

  defp pinned_model(_, _, model), do: model

  defp resolve_selection(preferences, :tts, provider, model, options) do
    case Offerings.resolve(:tts, provider, model) do
      {:ok, %Offering{} = offer} -> Offering.hints(offer, preferences, options)
      _ -> resolve(preferences, :tts, provider, model)
    end
  end

  defp resolve_selection(preferences, kind, provider, model, _options),
    do: resolve(preferences, kind, provider, model)

  def resolve(preferences, kind, _, _) when preferences in [nil, []] and kind != :tts, do: []

  def resolve(preferences, kind, provider, model) do
    case language_offering(kind, provider, model) do
      {:ok, %Offering{} = offer} -> Offering.hints(offer, preferences)
      {:ok, %STTOffering{} = offer} -> STTOffering.hints(offer, preferences)
      _ -> []
    end
  end

  defp language_offering(:stt, provider, model),
    do: Offerings.for_selection(:stt, provider, model)

  defp language_offering(kind, provider, model), do: Offerings.resolve(kind, provider, model)

  def indian_locale(preferences, locales) do
    Enum.find_value(preferences, [], fn tag ->
      Enum.find_value(locales, fn locale ->
        if tag == locale or tag <> "-IN" == locale, do: [locale]
      end)
    end)
  end

  def resolve_supported(preferences, values, multiple) do
    lookup = Map.new(values, fn code -> {String.downcase(code), code} end)

    codes =
      preferences
      |> Enum.map(fn tag ->
        key = String.downcase(tag)
        lookup[key] || lookup[key |> String.split("-", parts: 2) |> hd()]
      end)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    if multiple, do: codes, else: Enum.take(codes, 1)
  end
end
