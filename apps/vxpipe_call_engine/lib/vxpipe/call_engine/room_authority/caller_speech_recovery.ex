defmodule Vxpipe.CallEngine.RoomAuthority.CallerSpeechRecovery do
  @moduledoc false

  alias Vxpipe.CallEngine.RoomAuthority.State
  alias Vxpipe.CallEngine.Capability.SpeechToText
  alias Vxpipe.CallEngine.Archive.Recorder
  alias Vxpipe.CallEngine.Id

  alias Vxpipe.CallEngine.RoomAuthority.{
    ConnectionLifecycle,
    NativeInput,
    STSSourceCutover,
    STTAudioAdmission
  }

  defguard recovery_message?(message)
           when elem(message, 0) in [
                  :caller_recovery_withdrawn,
                  :caller_recovery_bound,
                  :vxpipe_stt_stalled,
                  :vxpipe_stt_gap,
                  :caller_recovery_prepared,
                  :caller_recovery_playout,
                  :caller_recovery_expired
                ]

  def handle({:caller_recovery_withdrawn, peer, id}, state),
    do: {:noreply, withdrawn(state, id, peer)}

  def handle({:caller_recovery_bound, peer, id}, state),
    do: {:noreply, bound(state, id, peer)}

  def handle({:vxpipe_stt_gap, capability, identity, generation}, state) do
    {:noreply, reporting_gap(state, capability, identity, generation)}
  end

  def handle({:vxpipe_stt_stalled, capability, identity, session, turn, offset}, state),
    do: {:noreply, stalled(state, capability, identity, session, turn, offset)}

  def handle({:caller_recovery_prepared, peer, id, token, result}, state),
    do: {:noreply, prepared(state, id, peer, token, result)}

  def handle({:caller_recovery_playout, peer, id, token, result}, state),
    do: {:noreply, playout(state, id, peer, token, result)}

  def handle({:caller_recovery_expired, id, ref}, state),
    do: {:noreply, expired(state, id, ref)}

  def handle(_stale, state), do: {:noreply, state}

  defp reporting_gap(state, capability, identity, generation) do
    with {:ok, id, connection} <-
           ConnectionLifecycle.authorized_speech_to_text(capability, identity, state),
         %{reporting_only?: true} <- state.speech_to_text_runtime[connection.participant_id],
         {:ok, binding} <- SpeechToText.input_binding(capability) do
      turn = connection.speech_to_text.turn

      case binding do
        %{reporting: :gap, retired_generation: ^generation} ->
          confirmed_gap(state, id, turn, generation)

        # A recording change can rotate the reporter without changing the
        # transcript interval. Its delayed notice cannot reopen the input.
        %{allocation_generation: current}
        when is_reference(generation) and current != generation and
               turn.allocation_generation == generation ->
          Vxpipe.CallEngine.RoomAuthority.InputTurns.discard_audio_turn(state, id)

        _stale ->
          state
      end
    else
      _ -> state
    end
  end

  defp confirmed_gap(state, id, turn, generation) do
    now = System.monotonic_time(:millisecond)

    episode = %{
      connection_id: id,
      token: Id.generate(:command),
      session: %{generation: generation},
      offset: now,
      started_ms: now,
      turn: :provider_failed,
      replacement: nil,
      room_turn_id: turn && turn.id
    }

    state = record(state, id, episode, :transcript_unavailable)

    state =
      cond do
        turn && turn.allocation_generation == generation ->
          Vxpipe.CallEngine.RoomAuthority.InputTurns.discard_audio_turn(state, id)

        is_nil(turn) and match?(%{connection_id: ^id}, state.speech_to_speech_capability) ->
          NativeInput.unavailable(state)

        true ->
          state
      end

    STSSourceCutover.refresh(state, id)
  end

  def bound(state, id, peer) do
    case state.connections[id] do
      %{pid: ^peer, speech_to_text: %{capability: capability}} = connection ->
        send(capability, {:caller_recovery_enabled, self(), true})

        case Map.get(connection, :speech_recovery) do
          previous when previous in [nil, :withdrawn] ->
            put_in(state.connections[id], Map.put(connection, :speech_recovery, :eligible))

          _ ->
            state
        end

      _ ->
        state
    end
  end

  def withdrawn(state, id, peer) do
    case state.connections[id] do
      %{pid: ^peer, speech_recovery: previous, speech_to_text: %{capability: capability}} ->
        send(capability, {:caller_recovery_enabled, self(), false})

        if awaiting_source?(state, previous) do
          state
        else
          cancel_timer(previous)
          set(state, id, :withdrawn)
        end

      _ ->
        state
    end
  end

  def stalled(state, capability, identity, session, turn, offset) do
    with {:ok, id, connection} <-
           ConnectionLifecycle.authorized_speech_to_text(capability, identity, state),
         true <- available?(state, id, connection),
         true <-
           turn == :provider_failed or
             match?(
               %{turn_ref: ^turn, allocation_generation: generation}
               when generation == session.generation,
               connection.speech_to_text.turn
             ) do
      generation = session.generation

      case Map.get(connection, :speech_recovery) do
        :eligible ->
          token = Id.generate(:command)

          episode = %{
            token: token,
            started_ms: System.monotonic_time(:millisecond),
            connection_id: id,
            room_turn_id: connection.speech_to_text.turn && connection.speech_to_text.turn.id,
            turn: turn,
            offset: offset,
            session: session,
            phase: :clearing,
            output_generation: nil,
            replacement: nil,
            hearing_done?: false,
            ready?: false,
            timer: nil
          }

          state =
            if turn == :provider_failed and
                 match?(%{connection_id: ^id}, state.speech_to_speech_capability) and
                 is_nil(connection.speech_to_text.turn),
               do: NativeInput.unavailable(state),
               else: state

          send(connection.pid, {:prepare_caller_recovery, self(), token})
          set(record(state, id, episode, :triggered), id, arm(episode, id, 5_000))

        %{replacement: ^generation} ->
          exit_to_carrier(
            state,
            id,
            if(turn == :provider_failed, do: :recognizer_failed, else: :repeat_stalled)
          )

        _ ->
          state
      end
    else
      _ -> state
    end
  end

  def prepared(state, id, peer, token, result) do
    with %{pid: ^peer, speech_recovery: %{token: ^token, phase: phase} = episode} = connection
         when phase in [:clearing, :rearming] <- state.connections[id],
         true <- available?(state, id, connection) do
      with {:ok, generation} <- result,
           {:ok, state, episode} <- replace(state, id, connection, episode) do
        request_hearing(state, id, peer, episode, generation)
      else
        {:error, reason} when reason in [:stale_stall, :ineligible] -> finish(state, id, episode)
        _ -> exit_to_carrier(state, id, :preparation_failed)
      end
    else
      _ -> state
    end
  end

  defp replace(state, _id, _connection, %{phase: :rearming} = episode),
    do: {:ok, state, episode}

  defp replace(state, id, connection, episode) do
    with {:ok, replacement} <-
           SpeechToText.replace_stalled(
             connection.speech_to_text.capability,
             episode.session,
             episode.turn,
             episode.offset
           ) do
      state = retire_interrupted_turn(state, id, episode.session.generation)
      {:ok, state, %{episode | replacement: replacement.generation}}
    end
  end

  # Gateway withdraws the existing playback grant on every source hold.
  # Keep the original deadline while waiting for the new microphone epoch.
  defp request_hearing(%{source_cutover: %{token: token}} = state, id, _peer, episode, _) do
    set(state, id, Map.put(%{episode | phase: :rebinding}, :source_hold, token))
  end

  defp request_hearing(state, id, peer, episode, generation) do
    send(peer, {:play_caller_recovery, self(), episode.token, :hearing, generation})
    episode = %{episode | phase: :hearing, output_generation: generation}
    set(record(state, id, episode, :hearing_requested), id, episode)
  end

  # An activity boundary belongs to its original recognizer. Never pair
  # an old start with a repeat from the replacement generation.
  defp retire_interrupted_turn(state, id, generation) do
    state
    |> Vxpipe.CallEngine.RoomAuthority.InputTurns.discard_audio_turn(id)
    |> Vxpipe.CallEngine.RoomAuthority.SpeechToSpeech.OriginRecovery.replace_interrupted(
      id,
      generation
    )
  end

  def source_reopened(state, id, token) do
    case state.connections[id] do
      %{speech_recovery: %{phase: :rebinding} = episode, speech_to_text: %{capability: stt}} =
          connection ->
        with true <- episode.source_hold == token and available?(state, id, connection),
             {:ok, %{allocation_generation: generation}} when generation == episode.replacement <-
               SpeechToText.input_binding(stt) do
          send(connection.pid, {:prepare_caller_recovery, self(), episode.token})
          recognizer_ready(state, id, %{episode | phase: :rearming})
        else
          _ -> finish(state, id, episode)
        end

      _ ->
        state
    end
  end

  defp recognizer_ready(state, id, episode) do
    maybe_repeat(record(state, id, episode, :recognizer_ready), id, %{episode | ready?: true})
  end

  def signal(state, id, signal) do
    case state.connections[id] do
      %{speech_recovery: %{phase: :clearing, turn: turn, session: session} = episode}
      when signal.kind == :turn_ended and signal.turn_ref == turn and
             signal.allocation_generation == session.generation ->
        finish(state, id, episode)

      %{speech_recovery: %{source_hold: token, replacement: generation}}
      when is_reference(token) and signal.kind == :connected and
             generation == signal.allocation_generation and state.source_cutover.token == token ->
        state

      %{speech_recovery: %{replacement: generation} = episode} = connection
      when is_reference(generation) and generation == signal.allocation_generation ->
        if available?(state, id, connection) do
          case signal.kind do
            :connected ->
              if STTAudioAdmission.synchronize(state, id) == :ok,
                do: recognizer_ready(state, id, episode),
                else: exit_to_carrier(state, id, :ingress_binding_failed)

            :turn_started ->
              send(connection.pid, {:stop_caller_recovery_cue, self(), episode.token})
              cancel_timer(episode)

              set(record(state, id, episode, :repeat_started), id, %{
                episode
                | phase: :speaking,
                  timer: nil
              })

            :turn_ended ->
              finish(record(state, id, episode, :repeat_completed), id, episode)

            _ ->
              state
          end
        else
          finish(state, id, episode)
        end

      _ ->
        state
    end
  end

  def playout(state, id, peer, token, status) do
    case state.connections[id] do
      %{pid: ^peer, speech_recovery: %{token: ^token} = episode} = connection ->
        cond do
          not available?(state, id, connection) ->
            finish(state, id, episode)

          episode.phase == :speaking ->
            state

          status != :completed ->
            exit_to_carrier(state, id, :playout_failed)

          episode.phase == :hearing ->
            maybe_repeat(record(state, id, episode, :hearing_completed), id, %{
              episode
              | hearing_done?: true
            })

          episode.phase == :repeat ->
            set(
              record(state, id, episode, :repeat_prompt_completed),
              id,
              arm(%{episode | phase: :awaiting_repeat}, id, 10_000)
            )

          true ->
            state
        end

      _ ->
        state
    end
  end

  defp awaiting_source?(
         %{source_cutover: %{token: token, reason: :policy, holds: holds}},
         %{source_hold: token, phase: :rebinding}
       ),
       do: MapSet.size(holds) == 0

  defp awaiting_source?(_, _), do: false

  @doc false
  def deadline_active?(available?, own_hold?), do: available? or own_hold?

  def expired(state, id, ref) do
    case state.connections[id] do
      %{speech_recovery: %{timer: {_, ^ref}} = episode} = connection ->
        if deadline_active?(available?(state, id, connection), awaiting_source?(state, episode)),
          do: exit_to_carrier(state, id, :deadline_expired),
          else: finish(state, id, episode)

      _ ->
        state
    end
  end

  defp maybe_repeat(state, id, %{ready?: true, hearing_done?: true, phase: :hearing} = episode) do
    send(
      state.connections[id].pid,
      {:play_caller_recovery, self(), episode.token, :repeat, episode.output_generation}
    )

    set(
      record(state, id, episode, :repeat_requested),
      id,
      arm(%{episode | phase: :repeat}, id, 5_000)
    )
  end

  defp maybe_repeat(state, id, episode), do: set(state, id, episode)

  defp available?(state, id, connection) do
    not State.caller_input_held?(state, connection.participant_id) and
      not STSSourceCutover.private_input_held?(state, id)
  end

  defp exit_to_carrier(state, id, reason) do
    connection = state.connections[id]
    cancel_timer(connection.speech_recovery)
    send(connection.pid, {:vxpipe_connection_unavailable, :speech_to_text_unavailable})
    episode = connection.speech_recovery

    details = %{
      "failed_phase" => Atom.to_string(episode.phase),
      "reason" => Atom.to_string(reason)
    }

    set(record(state, id, episode, :carrier_exit, details), id, :closing)
  end

  defp finish(state, id, episode) do
    cancel_timer(episode)
    send(state.connections[id].pid, {:stop_caller_recovery_cue, self(), episode.token})
    set(state, id, :eligible)
  end

  defp record(state, id, episode, phase, details \\ %{}) do
    recorder =
      Recorder.caller_recovery(
        state.archive_recorder,
        state.connections[id],
        episode,
        phase,
        details
      )

    %{state | archive_recorder: recorder}
  end

  defp set(state, id, episode), do: put_in(state.connections[id].speech_recovery, episode)

  defp arm(episode, id, ms) do
    cancel_timer(episode)
    ref = make_ref()
    timer = Process.send_after(self(), {:caller_recovery_expired, id, ref}, ms)
    %{episode | timer: {timer, ref}}
  end

  defp cancel_timer(%{timer: {timer, _}}), do: Process.cancel_timer(timer)
  defp cancel_timer(_episode), do: :ok
end
