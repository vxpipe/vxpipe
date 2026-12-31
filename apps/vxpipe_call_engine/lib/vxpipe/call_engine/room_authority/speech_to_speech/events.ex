defmodule Vxpipe.CallEngine.RoomAuthority.SpeechToSpeech.Events do
  @moduledoc false
  require Logger

  alias Vxpipe.CallEngine.RoomAuthority.{CallerIdle, EndCall, SpeechToSpeech, StartupReadiness}
  alias Vxpipe.CallEngine.RoomAuthority.SpeechToSpeech.ToolStartup

  defguard is_event(message)
           when elem(message, 0) in [
                  :vxpipe_sts_clip_input,
                  :vxpipe_sts_clip_input_down,
                  :vxpipe_sts_clip_released,
                  :vxpipe_sts_clip_skipped,
                  :vxpipe_sts_clip_request,
                  :vxpipe_sts_clip_segment,
                  :vxpipe_sts_clip_window,
                  :vxpipe_sts_clip_result,
                  :vxpipe_sts_clip_expired,
                  :vxpipe_sts_llm_receipt,
                  :vxpipe_sts_llm_played,
                  :vxpipe_sts_ready,
                  :vxpipe_remote_tools_ready,
                  :vxpipe_sts_readiness_timeout,
                  :vxpipe_sts_activity_origin_changed,
                  :vxpipe_sts_speech_started,
                  :vxpipe_sts_input_event,
                  :vxpipe_sts_data_reply,
                  :vxpipe_sts_turn_started,
                  :vxpipe_sts_agent_transcript,
                  :vxpipe_sts_reseed_room_barrier,
                  :vxpipe_sts_turn_completed,
                  :vxpipe_sts_interrupted,
                  :vxpipe_sts_tool_event,
                  :vxpipe_sts_tool_completion,
                  :vxpipe_sts_start_failed,
                  :vxpipe_sts_unavailable
                ]

  def handle({:vxpipe_sts_reseed_room_barrier, capability, reference}, state),
    do: {:noreply, SpeechToSpeech.AgentClips.history_barrier(state, capability, reference)}

  def handle({:vxpipe_sts_clip_input, key, pid}, state),
    do: {:noreply, SpeechToSpeech.AgentClips.attach(state, key, pid)}

  def handle({:vxpipe_sts_clip_input_down, monitor, :process, _, _}, state),
    do: EndCall.settle_sts_hangup(SpeechToSpeech.AgentClips.input_down(state, monitor))

  def handle({:vxpipe_sts_clip_released, key}, state),
    do: EndCall.settle_sts_hangup(SpeechToSpeech.AgentClips.released(state, key))

  def handle({:vxpipe_sts_clip_segment, key, seq, ms, request}, state),
    do: {:noreply, SpeechToSpeech.ClipUsage.segment(state, key, seq, ms, request)}

  def handle({:vxpipe_sts_clip_window, key, sequence, ms, request}, state),
    do: {:noreply, SpeechToSpeech.ClipUsage.window(state, key, sequence, ms, request)}

  def handle({:vxpipe_sts_clip_result, owner, ref, result}, state),
    do: EndCall.settle_sts_hangup(SpeechToSpeech.AgentClips.result(state, owner, ref, result))

  def handle({:vxpipe_sts_clip_expired, ref}, state),
    do: EndCall.settle_sts_hangup(SpeechToSpeech.AgentClips.expire(state, ref))

  def handle({:vxpipe_sts_clip_skipped, owner, turn, sequence, reason}, state) do
    EndCall.settle_sts_hangup(
      SpeechToSpeech.AgentClips.skip(state, owner, turn, sequence, reason)
    )
  end

  def handle({:vxpipe_sts_clip_request, owner, grant}, state) do
    EndCall.settle_sts_hangup(SpeechToSpeech.AgentClips.request(state, owner, grant))
  end

  def handle({:vxpipe_sts_llm_receipt, pid, ref, text, ms}, state) do
    {:noreply, Vxpipe.CallEngine.RoomAuthority.SpeechReplies.receipt(state, pid, ref, text, ms)}
  end

  def handle({:vxpipe_sts_llm_played, pid, ref, ms}, state) do
    {:noreply, Vxpipe.CallEngine.RoomAuthority.SpeechReplies.played(state, pid, ref, ms)}
  end

  def handle({:vxpipe_sts_ready, capability}, state) do
    if SpeechToSpeech.current?(state, capability) do
      ready(SpeechToSpeech.handle_ready(state, capability), state)
    else
      {:noreply, state}
    end
  end

  def handle({:vxpipe_sts_activity_origin_changed, capability, revision}, state) do
    {:noreply, SpeechToSpeech.handle_activity_origin_changed(state, capability, revision)}
  end

  def handle({:vxpipe_sts_speech_started, capability, agent_id, turn}, state) do
    {:noreply, SpeechToSpeech.handle_speech_started(state, capability, agent_id, turn)}
  end

  def handle({:vxpipe_sts_input_event, capability, evidence}, state) do
    {:noreply, SpeechToSpeech.handle_input_event(state, capability, evidence)}
  end

  def handle(
        {:vxpipe_sts_data_reply, capability, {:retry, id}, {:played, turn, sequence}, played},
        state
      ) do
    next =
      Vxpipe.CallEngine.RoomAuthority.DataRetry.native_played(
        state,
        capability,
        id,
        turn,
        sequence,
        played
      )

    {:noreply, next}
  end

  def handle({:vxpipe_sts_data_reply, capability, id, {:played, turn, sequence}, played}, state) do
    next =
      Vxpipe.CallEngine.RoomAuthority.NativeCue.played(
        state,
        capability,
        id,
        turn,
        sequence,
        played
      )

    {:noreply, next}
  end

  def handle({:vxpipe_sts_data_reply, capability, id, call, previous}, state) do
    {:noreply,
     Vxpipe.CallEngine.RoomAuthority.NativeCue.accepted(state, capability, id, call, previous)}
  end

  def handle({:vxpipe_sts_turn_started, capability, agent_id, turn, sequence}, state) do
    {:noreply, SpeechToSpeech.handle_turn_started(state, capability, agent_id, turn, sequence)}
  end

  def handle(
        {:vxpipe_sts_agent_transcript, capability, agent_id, text, turn, played, interval,
         sequence},
        state
      ) do
    {:noreply,
     SpeechToSpeech.handle_agent_transcript(
       state,
       capability,
       agent_id,
       text,
       turn,
       played,
       interval,
       sequence
     )}
  end

  def handle({:vxpipe_sts_turn_completed, capability, agent_id, turn, sequence}, state) do
    EndCall.settle_sts_hangup(
      CallerIdle.reconcile(
        SpeechToSpeech.handle_turn_completed(state, capability, agent_id, turn, sequence)
      )
    )
  end

  def handle(
        {:vxpipe_sts_interrupted, capability, agent_id, turn, played, prefix, sequence},
        state
      ) do
    EndCall.settle_sts_hangup(
      CallerIdle.reconcile(
        SpeechToSpeech.handle_interrupted(
          state,
          capability,
          agent_id,
          turn,
          played,
          prefix,
          sequence
        )
      )
    )
  end

  def handle({:vxpipe_sts_tool_event, capability, agent_id, evidence}, state) do
    {:noreply, SpeechToSpeech.handle_tool_event(state, capability, agent_id, evidence)}
  end

  def handle({:vxpipe_remote_tools_ready, owner, activation}, state) do
    ready(ToolStartup.tools_ready(state, owner, activation), state)
  end

  def handle({:vxpipe_sts_readiness_timeout, capability, deadline}, state) do
    ToolStartup.timeout(state, capability, deadline)
  end

  def handle({:vxpipe_sts_tool_completion, bridge, lease}, state) do
    case Vxpipe.CallEngine.RoomAuthority.ParticipantTransfer.RetiringSpeechSource.complete(
           state,
           bridge,
           lease
         ) do
      {:retire, result, capability, participant} ->
        if match?({:error, _}, result) do
          Logger.warning("Could not acknowledge the retired speech agent's transfer result",
            reason: elem(result, 1)
          )
        end

        {:noreply,
         Vxpipe.CallEngine.RoomAuthority.ParticipantTransfer.retire_source(
           state,
           capability,
           participant
         )}

      :unhandled ->
        {:noreply, SpeechToSpeech.Tools.handle_completion(state, bridge, lease)}
    end
  end

  # A synchronous start failure has no capability PID. Fence it to the same
  # activation and attachment, and ignore it if a replacement has already started
  # or the connection was attached again, even by the same subscriber.
  def handle(
        {:vxpipe_sts_start_failed, activation, id, attachment},
        %{
          speech_to_speech_capability: nil,
          speech_to_speech_runtime: %{activation_id: activation}
        } = state
      ) do
    case Map.get(state.connections, id) do
      %{attachment: ^attachment} ->
        StartupReadiness.reply({:error, :speech_to_speech_unavailable}, state)

      _stale ->
        {:noreply, state}
    end
  end

  def handle({:vxpipe_sts_unavailable, capability, reason}, state) do
    if SpeechToSpeech.current?(state, capability) and not state.speech_to_speech_ready? do
      StartupReadiness.reply({:error, :speech_to_speech_unavailable}, state)
    else
      state = SpeechToSpeech.handle_unavailable(state, capability, reason)
      {:noreply, CallerIdle.reconcile(state)}
    end
  end

  def handle(_invalid, state), do: {:noreply, state}

  defp ready({:ok, state}, _previous),
    do: StartupReadiness.reply(StartupReadiness.ready(state), state)

  defp ready({:error, _reason} = error, state), do: StartupReadiness.reply(error, state)
end
