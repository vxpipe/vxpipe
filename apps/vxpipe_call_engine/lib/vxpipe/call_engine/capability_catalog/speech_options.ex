defmodule Vxpipe.CallEngine.CapabilityCatalog.SpeechOptions do
  @moduledoc false

  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.Providers.Deepgram

  def speech_options(
        %CapabilitySelection{
          provider: "deepgram",
          kind: :speech_to_text,
          model: model,
          options: input
        } = selection
      ) do
    Deepgram.Speech.selection_options(
      :speech_to_text,
      model,
      input,
      CapabilitySelection.languages(selection)
    )
  end

  def speech_options(%CapabilitySelection{kind: :speech_to_speech} = selection) do
    alias Vxpipe.CallEngine.Speech.{Offering, Offerings}

    with {:ok, offer} <- Offerings.for_selection(:sts, selection.provider, selection.model),
         do: Offering.selection_options(offer, selection)
  end

  def speech_options(%CapabilitySelection{kind: :speech_to_text, provider: provider} = selection) do
    alias Vxpipe.CallEngine.Speech.{Offering, STTOffering, STTOfferings}
    languages = CapabilitySelection.languages(selection)

    with {:ok, catalog} <- STTOfferings.installed(provider),
         {:ok, offer} <- STTOfferings.fetch(catalog, :stt, provider, selection.model) do
      case offer do
        %STTOffering{} ->
          STTOffering.selection_options(offer, selection.options, languages, selection.vad)

        %Offering{} ->
          Offering.selection_options(offer, selection)
      end
    end
  end

  def speech_options(%CapabilitySelection{kind: :text_to_speech} = selection) do
    alias Vxpipe.CallEngine.Speech.{Offering, Offerings}

    with {:ok, offer} <- Offerings.for_selection(:tts, selection.provider, selection.model),
         do: Offering.selection_options(offer, selection)
  end

  def speech_options(_selection), do: {:error, :unsupported_capability}
end
