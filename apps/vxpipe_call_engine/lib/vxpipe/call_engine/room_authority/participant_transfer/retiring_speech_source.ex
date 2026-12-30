defmodule Vxpipe.CallEngine.RoomAuthority.ParticipantTransfer.RetiringSpeechSource do
  @moduledoc false

  alias Vxpipe.CallEngine.Capability.SpeechToSpeech.{ToolCompletions, Tree}
  alias Vxpipe.CallEngine.MediaPolicy.Authority
  alias Vxpipe.CallEngine.RoomAuthority.SpeechToSpeech
  alias Vxpipe.CallEngine.Tool.CompletionLease

  # A native actor can still owe the tool registry its terminal receipt.
  # Keep the tool owner separate from the active media binding.
  def retain(
        %{speech_to_speech_capability: %{participant_id: id, activation_id: activation} = binding} =
          state,
        %{source_participant_id: id, source_activation_id: activation} = request,
        mode
      ) do
    source = Map.fetch!(state.pending_agent_teardowns, request.source_capability)

    owned? = binding.participant_supervisor == source.participant_supervisor
    native? = binding.pid == request.source_capability

    case disposition(owned?, native?, mode) do
      :keep ->
        state

      :retain_tool ->
        state
        |> retain_tool_owner(request, binding.pid, source)
        |> detach(binding, request.tool_call_id, mode)

      :stop ->
        # A speech-with-LLM transfer is owned by its coordinator.
        %{SpeechToSpeech.stop(state) | speech_to_speech_runtime: nil}

      :replace ->
        detach(state, binding, nil, mode)
    end
  end

  # A coordinator can still transfer while its speech allocation is down.
  def retain(
        %{
          speech_to_speech_capability: nil,
          speech_to_speech_runtime: %{participant_id: id, activation_id: activation}
        } = state,
        %{source_participant_id: id, source_activation_id: activation},
        :detach
      ),
      do: %{state | speech_to_speech_runtime: nil, speech_to_speech_recovery: nil}

  def retain(state, _request, _mode), do: state

  @doc false
  def disposition(false, _, _), do: :keep
  def disposition(true, true, _), do: :retain_tool
  def disposition(true, false, :detach), do: :stop
  def disposition(true, false, :replace), do: :replace

  defp detach(state, binding, invocation_id, mode) do
    enforcers = Enum.reject([binding.pid, Map.get(binding, :ingress)], &is_nil/1)

    :ok =
      Authority.retire_connection_enforcers(
        state.media_policy_authority,
        binding.connection,
        enforcers
      )

    SpeechToSpeech.detach_for_transfer(state, invocation_id, mode)
  end

  defp retain_tool_owner(state, request, pid, source) do
    retiring =
      Map.merge(source, %{
        activation_id: request.source_activation_id,
        speech_monitor: Process.monitor(pid),
        completion_bridge: Tree.tool_completions(pid),
        invocation_id: request.tool_call_id
      })

    %{state | pending_agent_teardowns: Map.put(state.pending_agent_teardowns, pid, retiring)}
  end

  def complete(state, bridge, %CompletionLease{invocation_id: id} = lease) when is_pid(bridge) do
    Enum.find_value(state.pending_agent_teardowns, :unhandled, fn
      {capability, %{completion_bridge: ^bridge, invocation_id: ^id, participant_id: participant}} ->
        case ToolCompletions.acknowledge_retiring(bridge, lease) do
          :stale -> :unhandled
          result -> {:retire, result, capability, participant}
        end

      _other ->
        false
    end)
  end

  def complete(_state, _bridge, _lease), do: :unhandled
end
