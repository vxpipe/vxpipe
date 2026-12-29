defmodule Vxpipe.CallEngine.VoiceCatalog.NamedVoices do
  @moduledoc "Documented named voices for installed speech adapters; no remote discovery or synthesis."
  alias Vxpipe.CallEngine.VoiceCatalog.Query

  # Sources and model restrictions: ~/notes/vxpipe/docs/design/provider-voice-picker.md.
  alias Vxpipe.CallEngine.Speech.Models.GeminiVoices

  @openai ~w(alloy ash ballad beacon bossa brise calandria cedar cinder compas coral delta destello echo flitz gleam halo harema hornero juni luciernaga marin meridian nira noeul nuri pearl quartz ripple sage shida shimmer sillage stone tempo verse vesper willow)
  @flux ~w(hannah kit alexis cliff sienna cole brooke colin gemma haley heather miles sean bree brittany bruce conor donovan drew elise jack kai kelsey maeve marcelo marcus meena meghan naveen paige priya rufus sharon tanner wade wes)

  def filters, do: []
  def list(scope, query, _payload, _options), do: Query.page(entries(scope), query)
  def get(scope, id, _payload, _options), do: {:ok, Enum.find(entries(scope), &(&1.id == id))}

  defp entries(%{provider: "google", model: "gemini-3.8-live"}),
    do: presets(GeminiVoices.names())

  defp entries(%{provider: "openai", model: model})
       when model in ~w(gpt-live-1 gpt-live-1.1 gpt-live-1.2), do: named(@openai)

  defp entries(%{provider: "deepgram", model: "flux"}), do: named(@flux)

  defp entries(%{provider: provider, capability: "text_to_speech", model: model}) do
    case Vxpipe.CallEngine.Speech.Offerings.resolve(:tts, provider, model) do
      {:ok, offer} -> presets(offer.rules.voice_names)
      _ -> []
    end
  end

  defp entries(_), do: []
  defp presets(voices), do: Enum.map(voices, &%{id: &1, name: &1, attributes: []})
  defp named(names), do: Enum.map(names, &%{id: &1, name: String.capitalize(&1), attributes: []})
end
