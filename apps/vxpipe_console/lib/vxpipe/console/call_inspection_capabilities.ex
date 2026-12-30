defmodule Vxpipe.Console.CallInspectionCapabilities do
  @moduledoc "Projects model names and transcript labels for authorized call inspections."

  alias Vxpipe.CallEngine.Flow.CapabilitySelection

  def put(value, capabilities, sources) do
    value
    |> Map.put("capabilities", models(capabilities))
    |> put_transcript_sources(sources)
  end

  def name(:decisions), do: "Decisions"
  def name(:llm), do: "LLM"
  def name(:model_inference), do: "LLM"
  def name(:speech_to_text), do: "STT"
  def name(:text_to_speech), do: "TTS"
  def name(:speech_to_speech), do: "STS"
  def name(:tool), do: "Tool"
  def name(:telephony), do: "Telephony"

  defp models(capabilities) do
    [
      capabilities.speech_to_text,
      capabilities.llm,
      capabilities.text_to_speech,
      capabilities.speech_to_speech
    ]
    |> Enum.map(&capability/1)
    |> Enum.reject(&is_nil/1)
  end

  defp capability(nil), do: nil

  defp capability(%CapabilitySelection{} = selection) do
    options = Map.get(selection, :options, %{})

    %{
      "name" => name(selection.kind),
      "provider" => selection.provider,
      "model" =>
        Map.get(selection, :model) || Map.get(options, :model) || Map.get(options, "model")
    }
  end

  defp put_transcript_sources(value, nil), do: value

  defp put_transcript_sources(value, {caller, output}) do
    Map.put(value, "transcript_sources", %{
      "caller" => Atom.to_string(caller),
      "output" => Atom.to_string(output)
    })
  end
end
