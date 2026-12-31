defmodule Vxpipe.CallEngine.Flow.TranscriptRequirements do
  @moduledoc "Resolves one caller source after considering every agent, including transfer targets."

  alias Vxpipe.CallEngine.Speech.Offerings

  defstruct caller: :none, required_by: [], outputs: %{}, unresolved: []

  # A model's lack of native text is independent of the operator's decision
  # to transcribe. Pin an explicit absence so replay cannot lose a binding.
  def resolve(agents, caller_selection, participants) do
    requirements = resolve(agents, caller_selection)

    outputs =
      Map.new(requirements.outputs, fn {key, source} ->
        participant = Map.fetch!(participants, key)

        enabled =
          participant.capabilities.speech_to_text != nil or
            Map.get(participant, :inherit_speech_to_text, false)

        {key, if(source == :agent_stt and not enabled, do: :none, else: source)}
      end)

    %{requirements | outputs: outputs}
  end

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

  # Legacy calls always used the session's own agent transcript.
  @doc false
  def matches_legacy?(caller, caller, :sts) when caller in [:sts, :human_stt], do: true
  def matches_legacy?(_, _, _), do: false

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

  def opening_allowed?(_, :fixed), do: false
  def opening_allowed?(_, :wait_for_input), do: true

  def opening_allowed?(%{provider: provider, model: id}, _) do
    case Offerings.for_selection(:sts, provider, id) do
      {:ok, offer} -> not Map.get(offer.protocol.speech_protocol(), :wait_for_input_only?, false)
      _ -> false
    end
  end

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
