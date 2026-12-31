defmodule Vxpipe.CallEngine.PlanStartup.InlineSelections do
  @moduledoc "Enumerates compiled capability selections at their original Flow paths."

  alias Vxpipe.CallEngine.PlanStartup.EntryOpening
  alias Vxpipe.CallEngine.ResolvedCallPlan

  def all(plan) do
    selections =
      Enum.flat_map(ResolvedCallPlan.room_participants(plan), fn {ref, participant} ->
        for kind <- [
              :speech_to_text,
              :llm,
              :text_to_speech,
              :speech_to_speech
            ] do
          {Map.fetch!(participant.capabilities, kind), kind,
           ["participants", ref, "capabilities", Atom.to_string(kind)]}
        end
      end)

    # Room participants exclude Entry, so include its opening voice
    # at the recorded authored path.
    opening =
      case Map.get(plan.participants, "__entry__") do
        %{capabilities: %{text_to_speech: selection}} = entry when not is_nil(selection) ->
          [{selection, :text_to_speech, EntryOpening.voice_path(entry)}]

        _none ->
          []
      end

    decisions =
      case Map.get(plan, :decisions) do
        nil -> []
        selection -> [{selection, :decisions, ["defaults", "capabilities", "decisions"]}]
      end

    selections ++ opening ++ decisions
  end
end
