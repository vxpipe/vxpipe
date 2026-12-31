defmodule Vxpipe.CallEngine.Flow.TranscriptRequirements do
  @moduledoc "Resolves one caller source after considering every agent, including transfer targets."

  alias Vxpipe.CallEngine.Speech.Offerings

  defstruct caller: :none, required_by: [], outputs: %{}, unresolved: []

  def resolve(agents, caller_selection) do
    requirements = agents |> Enum.sort() |> Enum.reduce(%__MODULE__{}, &agent/2)

    caller =
      source(
        not is_nil(caller_selection),
        requirements.required_by != [],
        requirements.unresolved != [],
        map_size(requirements.outputs) > 0
      )

    %{
      requirements
      | caller: caller,
        required_by: Enum.reverse(requirements.required_by),
        unresolved: Enum.reverse(requirements.unresolved)
    }
  end

  @doc "Only complete choices supported by the installed transcript pipeline can be pinned."
  def supported?(requirements) do
    resolved?(requirements) and
      Enum.all?(requirements.outputs, fn {_, source} -> source == :sts end)
  end

  def resolved?(requirements),
    do: requirements.caller in [:human_stt, :sts, :none] and requirements.unresolved == []

  # Unknown retired models remain readable on historical plans. The startup
  # path still validates the actual speech session before accepting a new call.
  def requires_output?(%{provider: provider, model: id}) do
    case Offerings.for_selection(:sts, provider, id) do
      {:ok, offer} -> Offerings.public_model(offer).requires_output_stt
      _ -> false
    end
  end

  def requires_output?(_), do: false

  defp agent({key, :llm, _}, requirements), do: require_input(requirements, key, :llm_tts)

  defp agent({key, :speech_to_speech, selection}, requirements) do
    with %{provider: provider, model: id, options: options} <- selection,
         {:ok, offer} <- Offerings.for_selection(:sts, provider, id) do
      model = Offerings.public_model(offer)
      output = if model.requires_output_stt, do: :agent_stt, else: :sts

      requirements
      |> Map.update!(:outputs, &Map.put(&1, key, output))
      |> require_control(key, Map.get(options, "turn_control"))
      |> require_transcript(key, model.requires_input_stt)
    else
      _ -> %{requirements | unresolved: [key | requirements.unresolved]}
    end
  end

  defp require_control(requirements, key, "external"),
    do: require_input(requirements, key, :external)

  defp require_control(requirements, key, "hybrid"), do: require_input(requirements, key, :hybrid)
  defp require_control(requirements, _key, _mode), do: requirements

  defp require_transcript(requirements, key, true),
    do: require_input(requirements, key, :input_stt)

  defp require_transcript(requirements, _key, false), do: requirements

  defp require_input(requirements, key, reason),
    do: %{requirements | required_by: [{key, reason} | requirements.required_by]}

  @doc "Choose after binding validation. One known requirement suffices even with unresolved agents."
  def source(configured?, required?, unresolved?, has_speech?)
  def source(true, _, _, _), do: :human_stt
  def source(false, true, _, _), do: :missing
  def source(false, false, true, _), do: :unresolved
  def source(false, false, false, true), do: :sts
  def source(false, false, false, false), do: :none
end
