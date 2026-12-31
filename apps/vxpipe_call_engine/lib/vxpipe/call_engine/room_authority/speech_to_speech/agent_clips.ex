defmodule Vxpipe.CallEngine.RoomAuthority.SpeechToSpeech.AgentClips do
  @moduledoc "Retains the room turn and original connection while the agent transcribes playback."
  alias Vxpipe.CallEngine.Archive.Recorder
  alias Vxpipe.CallEngine.Id
  alias Vxpipe.CallEngine.RoomAuthority.SpeechReplies

  alias Vxpipe.CallEngine.RoomAuthority.SpeechToSpeech.{
    AgentTranscript,
    ClipUsage,
    Evidence,
    PendingClip
  }

  alias Vxpipe.CallEngine.MediaPolicy.Authority
  alias Vxpipe.CallEngine.Speech.{ClipGrant, ClipPermit}

  def request(state, owner, %ClipGrant{origin: o} = grant) do
    case claim(state, owner, o.turn, o.sequence) do
      {:ok, state, turn} ->
        admit(state, owner, turn, grant)

      :stale ->
        unless Enum.any?(state.agent_clips, &(&1.owner == owner and &1.grant.ref == grant.ref)),
          do: reject(owner, grant.ref)

        state
    end
  end

  defp admit(state, owner, turn, grant) do
    cond do
      not authorized?(state, owner, turn, grant, snapshot(state, grant)) ->
        reject(owner, grant.ref)
        defer_gap(state, owner, turn, :revoked)

      length(state.agent_clips) >= if(grant.stream, do: 3, else: 2) ->
        reject(owner, grant.ref)
        defer_gap(state, owner, turn, :capacity)

      true ->
        timer =
          Process.send_after(
            self(),
            {:vxpipe_sts_clip_expired, grant.ref},
            ClipGrant.deadline(grant),
            abs: true
          )

        permit = ClipPermit.new(grant, state.media_policy_authority)

        pending = %PendingClip{
          usage: ClipUsage.new(state),
          permit: permit,
          owner: owner,
          grant: grant,
          turn: turn,
          timer: timer
        }

        send(owner, {:vxpipe_sts_clip_granted, self(), grant.ref, permit})
        %{state | agent_clips: state.agent_clips ++ [pending]}
    end
  end

  defp claim(state, owner, key, seq) do
    with %{agent_id: agent, source_sequence: ^seq, text_published?: false} = turn <-
           Map.get(state.sts_turns, key),
         true <- Evidence.current_agent?(state, owner, agent),
         %{agent_transcription: binding} when not is_nil(binding) <-
           state.speech_to_speech_runtime,
         false <- Map.has_key?(turn, :clip_requested?) do
      claimed = Map.put(turn, :clip_requested?, true)
      activation = Recorder.participant_activation(state.archive_recorder, agent)

      {:ok, %{state | sts_turns: Map.put(state.sts_turns, key, claimed)},
       Map.put(turn, :activation_id, activation)}
    else
      _ -> :stale
    end
  end

  def skip(state, owner, key, seq, reason) do
    case claim(state, owner, key, seq) do
      {:ok, state, turn} -> defer_gap(state, owner, turn, reason)
      :stale -> state
    end
  end

  defp defer_gap(%{agent_clips: []} = state, owner, turn, reason),
    do: unavailable(state, owner, turn, reason)

  # Keep a bounded number of skipped turns in their original order.
  # At capacity release stalled text as gaps, retaining any in-flight
  # accounting until the input releases it or its real deadline passes.
  defp defer_gap(%{agent_clips: entries} = state, owner, turn, reason) do
    last = List.last(entries)

    cond do
      last.reported? ->
        unavailable(state, owner, turn, reason)

      length(last.following) < 16 ->
        updated = %{last | following: [{owner, turn, reason} | last.following]}
        %{state | agent_clips: List.replace_at(entries, -1, updated)}

      true ->
        head = Enum.find(entries, &(not &1.reported?))
        ClipPermit.revoke(head.permit)
        reject(head.owner, head.grant.ref)
        gap = %{head | status: {:error, :capacity}, outcome: head.outcome || :cancelled}

        entries =
          Enum.map(entries, fn
            ^head -> gap
            entry -> entry
          end)

        state = drain(%{state | agent_clips: entries})
        defer_gap(state, owner, turn, reason)
    end
  end

  defp reject(owner, ref), do: send(owner, {:vxpipe_sts_clip_rejected, self(), ref})

  # The input may be killed during a synchronous provider call. Monitor
  # its actual owner so cancellation does not depend on an after block.
  def attach(state, key, pid) when is_reference(key) and is_pid(pid) do
    entries =
      Enum.map(state.agent_clips, fn
        %{permit: %{key: ^key}, input_monitor: nil} = entry ->
          monitor = :erlang.monitor(:process, pid, tag: :vxpipe_sts_clip_input_down)
          %{entry | input_monitor: monitor}

        entry ->
          entry
      end)

    %{state | agent_clips: entries}
  end

  def attach(state, _, _), do: state

  def input_down(state, monitor) when is_reference(monitor) do
    entries =
      Enum.map(state.agent_clips, fn
        %{input_monitor: ^monitor} = entry ->
          ClipPermit.input_down(entry.permit)
          %{entry | input_monitor: :closed}

        entry ->
          entry
      end)

    drain(%{state | agent_clips: entries})
  end

  def input_down(state, _), do: state

  def released(state, key) do
    if Enum.any?(state.agent_clips, &(&1.permit.key == key)), do: drain(state), else: state
  end

  def result(state, owner, ref, result) do
    entries =
      Enum.map(state.agent_clips, fn
        %{owner: ^owner, grant: %{ref: ^ref}, status: :pending} = entry ->
          # A queued failure must close its input now, even when an
          # earlier output is still waiting for its own result.
          if match?({:ok, _}, result) do
            %{entry | status: result, outcome: :succeeded}
          else
            ClipPermit.revoke(entry.permit)
            %{entry | status: result}
          end

        entry ->
          entry
      end)

    drain(%{state | agent_clips: entries})
  end

  def abort(%{agent_clips: []} = state), do: %{state | clip_history_barrier: nil}

  def abort(state) do
    entries =
      Enum.map(state.agent_clips, fn entry ->
        ClipPermit.revoke(entry.permit)
        reject(entry.owner, entry.grant.ref)
        %{entry | status: {:error, :cancelled}}
      end)

    drain(%{state | agent_clips: entries, clip_history_barrier: nil}, true)
  end

  def expire(state, ref) do
    entries =
      Enum.map(state.agent_clips, fn
        %{grant: %{ref: ^ref}} = entry ->
          ClipPermit.revoke(entry.permit)
          reject(entry.owner, ref)
          %{entry | status: {:error, :timeout}}

        entry ->
          entry
      end)

    drain(%{state | agent_clips: entries})
  end

  defp drain(state, retiring? \\ false)

  defp drain(%{agent_clips: [%{status: status} = entry | _]} = state, retiring?)
       when status != :pending do
    # Live cancellation yields the room until the in-flight provider call
    # returns, the input dies, or the original deadline expires.
    remaining = ClipGrant.deadline(entry.grant) - System.monotonic_time(:millisecond)

    if wait_for_input?(retiring?, status, ClipPermit.delivering?(entry.permit), remaining) do
      wait_for_ack(state, entry)
    else
      settle(state, entry, retiring?)
    end
  end

  defp drain(state, _), do: release_history(state)

  @doc false
  def wait_for_input?(false, {:error, reason}, true, remaining),
    do: reason != :timeout and remaining > 0

  def wait_for_input?(_, _, _, _), do: false

  # Under prolonged overload the original input still occupies a slot.
  # Its gap has a place in history, but later turns need not wait for
  # the provider's final accounting. No third job can be admitted.
  defp wait_for_ack(%{agent_clips: [_ | rest]} = state, %{status: {:error, :capacity}} = entry) do
    state = report(%{state | agent_clips: rest}, entry, false, false)
    state = state |> release_history() |> drain()
    receipt = %{entry | reported?: true, following: []}
    %{state | agent_clips: [receipt | state.agent_clips]}
  end

  defp wait_for_ack(state, _), do: state

  defp settle(state, entry, retiring?) do
    Process.cancel_timer(entry.timer)
    if is_reference(entry.input_monitor), do: Process.demonitor(entry.input_monitor, [:flush])
    state = ClipUsage.collect(state, entry.permit, retiring?)
    [entry | rest] = state.agent_clips
    policy = if ClipPermit.active?(entry.permit), do: snapshot(state, entry.grant)

    permitted? =
      not is_nil(policy) and ClipGrant.complete?(entry.grant, ClipPermit.samples(entry.permit)) and
        authorized?(state, entry.owner, entry.turn, entry.grant, policy) and
        ClipPermit.settle(entry.permit)

    unless permitted?, do: ClipPermit.revoke(entry.permit)

    state =
      ClipUsage.finish(state, entry.permit.key, permitted? and policy.effective.save_transcripts)

    state = report(%{state | agent_clips: rest}, entry, permitted?, retiring?)
    state |> release_history() |> drain(retiring?)
  end

  defp report(state, %{reported?: true}, _, _), do: state

  defp report(state, entry, permitted?, retiring?) do
    state =
      with {:ok, text} when is_binary(text) and text != "" <- entry.status,
           true <- permitted? do
        {state, history} =
          AgentTranscript.recognized(
            state,
            entry.owner,
            entry.turn,
            text,
            entry.grant.origin.transcript_interval
          )

        SpeechReplies.recognized(state, entry.owner, entry.turn.provider_turn, history)
      else
        {:error, :cancelled} when retiring? -> gap(state, entry.turn, :cancelled)
        {:error, reason} -> unavailable(state, entry.owner, entry.turn, reason)
        _ -> unavailable(state, entry.owner, entry.turn, :unavailable)
      end

    send(entry.owner, {:vxpipe_sts_clip_settled, self(), entry.grant.ref})

    Enum.reduce(Enum.reverse(entry.following), state, fn {owner, turn, reason}, acc ->
      if retiring?, do: gap(acc, turn, reason), else: unavailable(acc, owner, turn, reason)
    end)
  end

  # A provider may reconnect while a retired output is still being
  # recognized. Its marker covers only earlier jobs from this activation.
  def history_barrier(%{speech_to_speech_capability: %{pid: owner}} = state, owner, ref)
      when is_pid(owner) and is_reference(ref) do
    refs =
      for %{owner: ^owner, grant: grant, reported?: false} <- state.agent_clips, do: grant.ref

    barrier = %{owner: owner, ref: ref, clips: refs}
    release_history(%{state | clip_history_barrier: barrier})
  end

  def history_barrier(state, _, _), do: state

  defp release_history(%{clip_history_barrier: nil} = state), do: state

  defp release_history(%{clip_history_barrier: barrier} = state) do
    if Enum.any?(state.agent_clips, &(&1.grant.ref in barrier.clips)) do
      state
    else
      if Evidence.current?(state, barrier.owner) do
        send(barrier.owner, {:vxpipe_sts_reseed_room_ready, self(), barrier.ref})
      end

      %{state | clip_history_barrier: nil}
    end
  end

  defp unavailable(state, owner, turn, reason) do
    state
    |> gap(turn, reason)
    |> SpeechReplies.recognized(owner, turn.provider_turn, nil)
  end

  defp gap(state, _, reason) when reason in [:silent, :not_requested], do: state

  defp gap(state, turn, reason) do
    code =
      if reason in [:unknown_playback, :revoked, :capacity, :timeout, :cancelled],
        do: reason,
        else: :unavailable

    recorder =
      Recorder.internal_fact(state.archive_recorder, :agent_transcript_unavailable,
        id: Id.generate(:event),
        participant_id: turn.agent_id,
        activation_id: turn.activation_id,
        connection_id: turn.connection_id,
        command_id: turn.command_id,
        correlation_id: turn.correlation_id,
        occurred_at: DateTime.utc_now(:millisecond),
        payload: %{"reason" => Atom.to_string(code)}
      )

    %{state | archive_recorder: recorder}
  end

  # A stalled policy owner must not consume the dialer's retirement
  # window or the remaining playback deadline. Deny when uncertain.
  defp snapshot(state, grant) do
    remaining = ClipGrant.deadline(grant) - System.monotonic_time(:millisecond)
    if remaining > 0, do: Authority.snapshot(state.media_policy_authority, min(100, remaining))
  catch
    :exit, _ -> nil
  end

  defp authorized?(state, owner, turn, %{origin: o} = grant, policy) do
    with true <- Evidence.current_agent?(state, owner, o.agent),
         %{agent_transcription: binding} when not is_nil(binding) <-
           state.speech_to_speech_runtime,
         {id, connection} <- Evidence.agent_connection(state),
         true <- id == turn.connection_id and connection.pid == turn.connection,
         true <-
           same_output?(
             o,
             state.speech_to_speech_capability,
             {id, connection},
             Map.get(connection, :output_generation, 0)
           ) do
      ClipGrant.valid?(grant, policy)
    else
      _ -> false
    end
  end

  @doc false
  def same_output?(
        %{
          activation: a,
          connection: c,
          listener: listener,
          sink: sink,
          frame: frame,
          generation: generation
        },
        %{activation_id: a, input_handle: %{identity: frame}},
        {c, %{participant_id: listener, output_sink: sink}},
        generation
      ),
      do: true

  def same_output?(_, _, _, _), do: false
end
