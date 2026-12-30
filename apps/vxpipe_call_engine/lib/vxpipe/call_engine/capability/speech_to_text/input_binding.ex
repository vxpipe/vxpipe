defmodule Vxpipe.CallEngine.Capability.SpeechToText.InputBinding do
  @moduledoc "The active recognizer and its installed permission intervals for a room input."

  alias Vxpipe.CallEngine.MediaPolicy.{Snapshot, SpeechToTextDemand}
  alias Vxpipe.CallEngine.Speech.Allocation

  def build(state, {:ok, resource, status}) do
    source = state.identity.participant_id
    allocation_generation = allocation_generation(state.session, status)

    {:ok,
     %{
       identity: state.identity,
       media_format: Map.take(state.media_format, [:codec, :sample_rate, :channels]),
       resource: resource,
       status: status,
       allocation_generation: allocation_generation,
       reporting: reporting(state, allocation_generation),
       retired_generation: state.retired_reporter && state.retired_reporter.generation,
       retired_resource: state.retired_reporter && state.retired_reporter.resource,
       audio_origin: audio_origin(state, status),
       activity_origin: activity_origin(state, status),
       source_intervals: SpeechToTextDemand.source_intervals(state.policy, source),
       demanded?: demanded?(state.policy, source, state.activity_agent_id),
       policy_intervals: [state.policy_revision]
     }}
  end

  defp demanded?(nil, _, _), do: :unknown
  defp demanded?(policy, source, agent), do: SpeechToTextDemand.required?(policy, source, agent)

  defp reporting(
         %{reporting_only?: true, private_allocation: nil, activity_agent_id: nil} = state,
         generation
       ) do
    cond do
      is_reference(generation) -> :active
      state.session == nil and state.retired_reporter != nil -> :gap
      true -> :required
    end
  end

  defp reporting(_, _), do: :required

  defp allocation_generation(%Allocation{generation: generation} = allocation, :ready) do
    if Allocation.valid?(allocation), do: generation
  end

  defp allocation_generation(_allocation, _status), do: nil

  defp audio_origin(
         %{session: session, policy: %Snapshot{} = policy} = state,
         :ready
       )
       when not is_nil(session) do
    source = state.identity.participant_id
    agent = state.activity_agent_id

    if is_binary(agent) and Allocation.valid?(session) and
         SpeechToTextDemand.required?(policy, source, agent) do
      %{
        allocation_generation: session.generation,
        audio_input_interval: Snapshot.interval(policy, :audio_input, source),
        audio_output_interval: Snapshot.interval(policy, :audio_output, source),
        agent_id: agent
      }
    end
  end

  defp audio_origin(_state, _status), do: nil

  defp activity_origin(%{policy: %Snapshot{} = policy} = state, status) do
    source = state.identity.participant_id

    if SpeechToTextDemand.activity_required?(policy, source, state.activity_agent_id),
      do: audio_origin(state, status)
  end

  defp activity_origin(_state, _status), do: nil
end
