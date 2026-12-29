defmodule Vxpipe.CallEngine.VoiceCatalog.NamedVoices do
  @moduledoc "Documented named voices for installed speech adapters; no remote discovery or synthesis."
  alias Vxpipe.CallEngine.VoiceCatalog.Query

  def filters, do: []
  def list(scope, query, _payload, _options), do: Query.page(entries(scope), query)
  def get(scope, id, _payload, _options), do: {:ok, Enum.find(entries(scope), &(&1.id == id))}

  defp entries(%{provider: provider, capability: capability, model: model})
       when capability in ["speech_to_speech", "text_to_speech"] do
    kind = if capability == "speech_to_speech", do: :sts, else: :tts

    case Vxpipe.CallEngine.Speech.Offerings.resolve(kind, provider, model) do
      {:ok, offer} ->
        if function_exported?(offer.model, :voice_label, 1),
          do:
            Enum.map(
              offer.rules.voice_names,
              &%{id: &1, name: offer.model.voice_label(&1), attributes: []}
            ),
          else: presets(offer.rules.voice_names)

      _ ->
        []
    end
  end

  defp entries(_), do: []
  defp presets(voices), do: Enum.map(voices, &%{id: &1, name: &1, attributes: []})
end
