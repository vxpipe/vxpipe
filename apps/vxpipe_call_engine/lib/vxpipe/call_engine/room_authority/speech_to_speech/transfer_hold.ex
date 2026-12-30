defmodule Vxpipe.CallEngine.RoomAuthority.SpeechToSpeech.TransferHold do
  @moduledoc """
  Decide whether the outgoing speech actor can remain the authorized source
  of a transfer while its caller input is closed. The capability proves
  provider quiescence. The room owns the caller and tool identities.
  """

  alias Vxpipe.CallEngine.Capability.SpeechToSpeech, as: Capability
  alias Vxpipe.CallEngine.RoomAuthority.SpeechToSpeech.{ActivityControl, Evidence}
  alias Vxpipe.CallEngine.RoomAuthority.STTAudioAdmission

  def take(%{speech_to_speech_capability: nil}, _, _), do: :absent

  def take(state, reason, fresh?) do
    if ActivityControl.mode(state) in ["external", "hybrid"] do
      hold_activity(state, reason, fresh?)
    else
      result = Capability.hold(state.speech_to_speech_capability.pid)
      if reason == :transfer and result == :ok, do: :retire_input, else: :cancel_tools
    end
  catch
    :exit, _ ->
      if ActivityControl.mode(state) in ["external", "hybrid"], do: :stop, else: :cancel_tools
  end

  defp hold_activity(state, reason, fresh?) do
    actor = state.speech_to_speech_capability

    with true <- new_transfer?(reason, fresh?, is_nil(state.speech_to_speech_recovery)),
         %{request: request} <- state.pending_participant_transfer,
         true <- source?(actor, request),
         true <- held_caller?(state, request),
         {:ok, call} <- initiating_tool(state, request) do
      case Capability.hold(actor.pid, {:activity_transfer, call}) do
        :ok -> :retire_input
        {:error, :unsafe_hold} -> fence_before_stop(actor.pid)
        _unavailable -> :stop
      end
    else
      _unproven -> fence_before_stop(actor.pid)
    end
  end

  # Only an ineligible request or a rejection before the provider fence
  # still needs the ordinary hold. A timed-out hold must never be repeated.
  defp fence_before_stop(pid) do
    _ = Capability.hold(pid)
    :stop
  end

  @doc false
  def new_transfer?(reason, fresh?, stable?), do: reason == :transfer and fresh? and stable?

  defp source?(%{input_epoch: epoch, activity_turn: nil, ingress: ingress} = actor, request)
       when is_reference(epoch) and is_pid(ingress) do
    actor.pid == request.source_capability and
      actor.participant_id == request.source_participant_id and
      actor.activation_id == request.source_activation_id and
      actor.connection_id == request.connection_id
  end

  defp source?(_, _), do: false

  defp held_caller?(state, request) do
    id = request.connection_id

    with %{reason: :transfer, phase: :holding, connection_id: ^id, ingress_close_ok?: true} = hold <-
           state.source_cutover,
         true <- MapSet.member?(hold.holds, :transfer),
         {^id, caller} <- Evidence.agent_connection(state),
         {:ok, ^caller} <- STTAudioAdmission.controlled_source(state, id) do
      caller.pid == hold.connection and caller.room_monitor == hold.attachment and
        caller.participant_id == request.caller_participant_id and
        (is_nil(request.attachment) or caller.attachment == request.attachment)
    else
      _not_held -> false
    end
  end

  # A provider transfer is waiting on its own result. No other accepted
  # tool can be used to keep this actor alive through the handoff.
  defp initiating_tool(state, %{request_origin: :sts} = request) do
    with [{ref, pending}] <- Map.to_list(state.sts_tool_calls),
         %{name: "transfer", context: context, evidence: evidence} <- pending,
         false <- Map.get(pending, :delivery_unavailable?, false),
         true <- pending.tool_call_id == request.tool_call_id,
         true <-
           context.native_call == ref and context.source_capability == request.source_capability,
         true <-
           context.activation_id == request.source_activation_id and
             context.attachment == request.attachment,
         true <- evidence.epoch == state.speech_to_speech_capability.input_epoch,
         true <- Evidence.pending_tool_scope_current?(state, evidence) do
      {:ok, ref}
    else
      _unrelated -> :error
    end
  end

  defp initiating_tool(%{sts_tool_calls: calls}, _) when map_size(calls) == 0, do: {:ok, nil}
  defp initiating_tool(_, _), do: :error
end
