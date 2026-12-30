defmodule Vxpipe.CallEngine.RoomAuthority.STSSourceCutover do
  @moduledoc false

  alias Vxpipe.CallEngine.Capability.SpeechToText
  alias Vxpipe.CallEngine.Diagnostics.ProbeCapture
  alias Vxpipe.CallEngine.Media.{Ingress, STSIngress}
  alias Vxpipe.CallEngine.RoomAuthority.{ConnectionLifecycle, State, STTAudioAdmission}
  alias Vxpipe.CallEngine.RoomAuthority.STSSourceCutover.{NativeInput, RetainedInput}
  alias Vxpipe.CallEngine.RoomAuthority.SpeechToSpeech

  @connection_budget_ms 8_000
  @room_budget_ms 9_000

  def origin_invalidated(state, ingress, identity, origin, producer_generation) do
    if ConnectionLifecycle.current_source_ingress?(state, ingress, identity) do
      old_generation =
        if is_reference(producer_generation),
          do: producer_generation,
          else: if(is_map(origin), do: Map.get(origin, :allocation_generation))

      # Absence observed at the ingress is itself authoritative. A live
      # lookup here may return a replacement which has already connected.
      invalidate(state, identity.connection_id, ingress, old_generation || :no_producer)
    else
      state
    end
  end

  defp invalidate(%{source_cutover: nil} = state, id, ingress, generation) do
    case RetainedInput.capture(state, id) do
      {:ok, connection, retained} ->
        case Ingress.confirm_source_hold(ingress) do
          :ok -> start_hold(state, :policy, generation, {:ok, id, connection}, retained)
          _ -> state
        end

      :error ->
        hold(state, :policy, generation)
    end
  end

  defp invalidate(state, _id, _ingress, generation), do: hold(state, :policy, generation)

  def hold(%State{} = state, reason), do: hold(state, reason, nil)

  def hold(%State{source_cutover: %{phase: :failed}} = state, _, _), do: state

  def hold(%State{source_cutover: %{phase: :armed}} = state, _reason, _generation),
    do: fail(state, :source_changed_during_release)

  def hold(%State{source_cutover: %{} = cutover} = state, :transfer, _) do
    case RetainedInput.promote(state, cutover) do
      {:ok, promoted} -> transfer_hold(state, promoted)
      :error -> fail(state, :source_changed_during_release)
    end
  end

  def hold(%State{source_cutover: %{} = cutover} = state, :policy, previous)
      when is_reference(previous) or previous == :no_producer do
    # A second invalidation revokes earlier readiness, including an arm
    # already in flight. Its reply must never release the old epoch.
    cutover = %{
      cutover
      | old_stt_generation: previous,
        stt_ready?: false,
        fresh_stt?: false,
        restart_policy?: cutover.phase == :arming
    }

    refresh(%{state | source_cutover: cutover}, cutover.connection_id)
  end

  def hold(%State{source_cutover: %{}} = state, _, _), do: state

  def hold(%State{pending_participant_transfer: %{request: request}} = state, :transfer, previous) do
    id = request.connection_id

    case RetainedInput.capture(state, id) do
      {:ok, connection, binding} ->
        start_hold(state, :transfer, previous, {:ok, id, connection}, binding)

      :error ->
        start_hold(state, :transfer, previous, source_connection(state), nil)
    end
  end

  def hold(%State{} = state, reason, old_generation) when reason in [:transfer, :policy] do
    start_hold(state, reason, old_generation, source_connection(state), nil)
  end

  def hold(%State{} = state, _reason, _old_generation), do: state

  defp transfer_hold(state, cutover) do
    # A pending transfer owns its deadline until it releases the hold.
    cutover = if cutover.phase == :held, do: cancel_wait(cutover), else: cutover
    holds = MapSet.put(cutover.holds, :transfer)
    cutover = %{cutover | holds: holds, release_requested?: false}
    state = %{state | source_cutover: cutover}

    # A retry during recovery shares the replacement requested by the
    # original hold. It must not retire it again or forget a stale generation.
    if cutover.phase == :held and is_nil(cutover.stt_replacement),
      do: NativeInput.retire(cutover.connection_id, state),
      else: state
  end

  defp start_hold(state, reason, old_generation, source, retained) do
    with {:ok, connection_id, connection} <- source,
         true <- Map.get(connection, :source_control?, false) do
      token = make_ref()
      _ = ProbeCapture.hold_source(state.snapshot, connection_id, token)
      ingress_close_ok? = close_inputs(state, connection) == :ok
      deadline_ms = System.monotonic_time(:millisecond) + @connection_budget_ms

      request_id =
        :gen_server.send_request(
          connection.pid,
          {:vxpipe_sts_source_hold,
           %{attachment: connection.room_monitor, token: token, deadline_ms: deadline_ms}}
        )

      timer =
        Process.send_after(self(), {:vxpipe_sts_source_cutover_timeout, token}, @room_budget_ms)

      old_generation =
        old_generation || stt_generation(connection)

      cutover = %{
        connection_id: connection_id,
        connection: connection.pid,
        attachment: connection.room_monitor,
        token: token,
        request_id: request_id,
        timer: timer,
        timer_token: token,
        restart_policy?: false,
        deadline_ms: deadline_ms,
        phase: :holding,
        reason: reason,
        holds: if(reason == :policy, do: MapSet.new(), else: MapSet.new([reason])),
        receipt: nil,
        active_epoch: nil,
        old_stt_generation: old_generation,
        stt_ready?: is_nil(Map.get(connection, :speech_to_text)),
        release_requested?: reason == :policy,
        retained_input: retained,
        stt_replacement: nil,
        sts_ready?: not is_nil(retained) or SpeechToSpeech.ready?(state),
        ingress_close_ok?: ingress_close_ok?,
        fresh_stt?: false,
        policy_from: nil
      }

      %{state | source_cutover: cutover}
    else
      false -> state
      {:error, _reason} -> state
    end
  catch
    :exit, _reason -> state
  end

  def release(%State{source_cutover: nil}), do: :not_applicable

  def release(%State{source_cutover: cutover} = state) do
    holds = MapSet.delete(cutover.holds, :transfer)

    cutover = %{
      cutover
      | holds: holds,
        release_requested?: MapSet.size(holds) == 0,
        sts_ready?:
          SpeechToSpeech.ready?(state) or
            (is_nil(state.speech_to_speech_capability) and is_nil(state.speech_to_speech_recovery))
    }

    state = %{state | source_cutover: cutover}
    # A replacement may connect before the room has attached it, after
    # acknowledgement retired its predecessor. Inspect it again on release.
    if cutover.phase == :held and not cutover.stt_ready?,
      do: resume_held(state),
      else: maybe_arm(state)
  end

  def policy_bound(state, capability, identity, retired) do
    case ConnectionLifecycle.authorized_speech_to_text(capability, identity, state) do
      {:ok, id, %{speech_to_text: %{turn: %{allocation_generation: ^retired}}}}
      when is_reference(retired) ->
        # A concurrent hold may have already cleared the ingress. Only
        # the policy enforcer knows which producer it actually replaced.
        state
        |> Vxpipe.CallEngine.RoomAuthority.InputTurns.discard_audio_turn(id)
        |> refresh(id)

      {:ok, id, _connection} ->
        refresh(state, id)

      _stale ->
        state
    end
  end

  # Only the room's installation of the requested replacement can change
  # the recognizer identity. From then on the exact pair must still match.
  def recognizer_bound(
        %{
          source_cutover:
            %{phase: :held, connection_id: id, stt_replacement: :requested} = cutover
        } = state,
        id,
        capability,
        ingress
      ) do
    cutover = RetainedInput.replace(cutover, capability, ingress)
    %{state | source_cutover: %{cutover | stt_replacement: :attached}}
  end

  def recognizer_bound(state, _id, _capability, _ingress), do: state

  def refresh(%State{source_cutover: %{phase: :held, connection_id: id}} = state, id),
    do: resume_held(state)

  def refresh(state, _id), do: state

  defp resume_held(state) do
    state = bind_observed_source(state)

    state =
      if native_ready?(state) and is_map(state.speech_to_speech_recovery),
        do: SpeechToSpeech.recover(state),
        else: state

    maybe_arm(state)
  end

  def connected(
        %State{source_cutover: %{connection_id: connection_id} = cutover} = state,
        connection_id,
        capability,
        signal
      ) do
    with %{speech_to_text: %{capability: ^capability}} <-
           Map.get(state.connections, connection_id),
         true <- signal.kind == :connected,
         true <- signal.allocation_generation != cutover.old_stt_generation,
         {:ok, %{allocation_generation: generation}} <- SpeechToText.input_binding(capability),
         true <- generation == signal.allocation_generation do
      case cutover.phase do
        :holding ->
          %{state | source_cutover: %{cutover | fresh_stt?: true}}

        :held ->
          state |> bind_observed_source() |> maybe_arm()

        _other ->
          state
      end
    else
      _not_current -> state
    end
  catch
    :exit, _reason -> state
  end

  def connected(%State{} = state, _connection_id, _capability, _signal), do: state

  def handle_response(
        message,
        %State{source_cutover: %{request_id: request_id}} = state
      )
      when is_reference(request_id) do
    case :gen_server.check_response(message, request_id) do
      {:reply, result} -> response(result, state)
      {:error, reason} -> fail(state, {:connection_unavailable, reason})
      :no_reply -> :unmatched
    end
  end

  def handle_response(
        message,
        %State{source_cutover: %{late_request_id: request_id, phase: :failed}} = state
      ) do
    case :gen_server.check_response(message, request_id) do
      {:reply, _late_result} -> state
      {:error, _reason} -> state
      :no_reply -> :unmatched
    end
  end

  def handle_response(_message, _state), do: :unmatched

  def timeout(_token, %State{source_cutover: %{phase: :armed}} = state), do: state

  def timeout(token, %State{source_cutover: %{timer_token: token}} = state)
      when is_reference(token) do
    fail(state, :deadline_elapsed)
  end

  def timeout(_token, state), do: state

  def connection_down(
        connection_id,
        %State{source_cutover: %{connection_id: connection_id}} = state
      ),
      do: fail(state, :connection_unavailable)

  def connection_down(_connection_id, state), do: state

  def private_input_held?(%State{source_cutover: %{connection_id: connection_id}}, connection_id),
    do: true

  def private_input_held?(_state, _connection_id), do: false

  def active?(%State{source_cutover: cutover}), do: is_map(cutover)

  def native_ready?(%State{source_cutover: %{stt_ready?: ready?}}), do: ready?
  def native_ready?(_state), do: false

  defp response({:ok, receipt}, %State{source_cutover: %{phase: :holding} = cutover} = state) do
    Process.cancel_timer(cutover.timer)

    if valid_receipt?(receipt, cutover) and RetainedInput.current?(state, cutover) do
      state = %{
        state
        | source_cutover: %{
            cutover
            | phase: :held,
              receipt: receipt,
              timer: nil,
              timer_token: nil
          }
      }

      state = if cutover.ingress_close_ok?, do: retire_source_recognizer(state), else: state
      resume_held(state)
    else
      fail(state, :invalid_source_receipt)
    end
  end

  defp response({:ok, epoch}, %State{source_cutover: %{phase: :arming} = cutover} = state)
       when epoch == cutover.active_epoch do
    Process.cancel_timer(cutover.timer)

    cond do
      not RetainedInput.current?(state, cutover) ->
        fail(state, :source_changed_during_release)

      cutover.restart_policy? or MapSet.size(cutover.holds) > 0 ->
        restart_hold(state, cutover)

      match?(
        %{handoff: %{source_token: token}} when token == cutover.token,
        state.pending_participant_transfer
      ) ->
        %{state | source_cutover: %{cutover | phase: :armed}}

      true ->
        case reopen(state, epoch) do
          {:ok, state} ->
            _ =
              ProbeCapture.commit_source(
                state.snapshot,
                cutover.connection_id,
                cutover.token,
                epoch
              )

            Vxpipe.CallEngine.RoomAuthority.CallerSpeechRecovery.source_reopened(
              %{state | source_cutover: nil},
              cutover.connection_id,
              cutover.token
            )

          {:error, reason, state} ->
            fail(state, reason)
        end
    end
  end

  defp response({:error, reason}, state), do: fail(state, {:source_rejected, reason})
  defp response(_unexpected, state), do: fail(state, :invalid_source_response)

  @doc false
  def release_allowed?(count, requested?, closed?),
    do: count == 0 and requested? and closed?

  defp released?(hold),
    do: release_allowed?(MapSet.size(hold.holds), hold.release_requested?, hold.ingress_close_ok?)

  @doc false
  def after_hold(false, _, _), do: :hold
  def after_hold(true, false, _), do: :wait_for_stt
  def after_hold(true, true, false), do: :wait_for_sts
  def after_hold(true, true, true), do: :arm

  defp maybe_arm(%State{source_cutover: %{phase: :held} = cutover} = state) do
    case after_hold(released?(cutover), cutover.stt_ready?, cutover.sts_ready?) do
      :hold -> state
      :arm -> arm(state, cancel_wait(cutover))
      :wait_for_stt -> %{state | source_cutover: await_recognizer(cutover)}
      :wait_for_sts -> %{state | source_cutover: cancel_wait(cutover)}
    end
  end

  defp maybe_arm(state), do: state

  # A terminally missing producer must not leave the microphone
  # closed forever. A recheck cannot extend this deadline.
  defp await_recognizer(%{timer: nil} = cutover) do
    token = make_ref()

    timer =
      Process.send_after(self(), {:vxpipe_sts_source_cutover_timeout, token}, @room_budget_ms)

    %{cutover | timer: timer, timer_token: token}
  end

  defp await_recognizer(cutover), do: cutover

  defp cancel_wait(%{timer: nil} = cutover), do: cutover

  defp cancel_wait(cutover) do
    Process.cancel_timer(cutover.timer)
    %{cutover | timer: nil, timer_token: nil}
  end

  defp arm(state, cutover) do
    if RetainedInput.current?(state, cutover),
      do: request_arm(state, cutover),
      else: fail(state, :source_changed_during_release)
  end

  defp request_arm(state, cutover) do
    timer_token = make_ref()
    active_epoch = make_ref()
    deadline_ms = System.monotonic_time(:millisecond) + @connection_budget_ms

    request_id =
      :gen_server.send_request(
        cutover.connection,
        {:vxpipe_sts_source_arm,
         %{
           attachment: cutover.attachment,
           token: cutover.token,
           receipt: cutover.receipt,
           active_epoch: active_epoch,
           deadline_ms: deadline_ms
         }}
      )

    timer =
      Process.send_after(
        self(),
        {:vxpipe_sts_source_cutover_timeout, timer_token},
        @room_budget_ms
      )

    %{
      state
      | source_cutover: %{
          cutover
          | request_id: request_id,
            timer: timer,
            timer_token: timer_token,
            deadline_ms: deadline_ms,
            phase: :arming,
            active_epoch: active_epoch
        }
    }
  end

  # An onward transfer can take over a policy hold. Once that transfer
  # rolls back, a new policy change must keep the replacement recognizer.
  defp restart_reason(%{restart_policy?: true, reason: :transfer, retained_input: %{}} = hold) do
    if MapSet.member?(hold.holds, :transfer), do: :transfer, else: :policy
  end

  defp restart_reason(%{restart_policy?: true}), do: :policy
  defp restart_reason(cutover), do: cutover.reason

  defp restart_hold(state, cutover) do
    case Map.get(state.connections, cutover.connection_id) do
      %{source_control?: true} = connection ->
        with :ok <- close_inputs(state, connection) do
          token = make_ref()
          _ = ProbeCapture.hold_source(state.snapshot, cutover.connection_id, token)
          deadline_ms = System.monotonic_time(:millisecond) + @connection_budget_ms

          request_id =
            :gen_server.send_request(
              connection.pid,
              {:vxpipe_sts_source_hold,
               %{attachment: connection.room_monitor, token: token, deadline_ms: deadline_ms}}
            )

          timer =
            Process.send_after(
              self(),
              {:vxpipe_sts_source_cutover_timeout, token},
              @room_budget_ms
            )

          %{
            state
            | source_cutover: %{
                cutover
                | token: token,
                  request_id: request_id,
                  timer: timer,
                  timer_token: token,
                  reason: restart_reason(cutover),
                  stt_replacement: nil,
                  restart_policy?: false,
                  deadline_ms: deadline_ms,
                  phase: :holding,
                  receipt: nil,
                  active_epoch: nil,
                  stt_ready?: is_nil(Map.get(connection, :speech_to_text)),
                  ingress_close_ok?: true
              }
          }
        else
          {:error, reason} -> fail(state, reason)
        end

      _source_gone ->
        fail(state, :source_unavailable)
    end
  end

  # Transport acknowledgement is not media admission. Keep the microphone
  # closed until the transfer owner verifies the original graph one last time.
  def complete_transfer(
        %State{source_cutover: %{phase: :armed, token: token, active_epoch: epoch} = hold} = state,
        token,
        epoch,
        preparation
      ) do
    with true <- released?(hold),
         {:ok, state} <- release_destination(state, preparation),
         :ok <- open_stt(state, epoch) do
      _ = ProbeCapture.commit_source(state.snapshot, hold.connection_id, token, epoch)

      {:ok,
       Vxpipe.CallEngine.RoomAuthority.CallerSpeechRecovery.source_reopened(
         %{state | source_cutover: nil},
         hold.connection_id,
         token
       )}
    else
      _failed -> {:error, :source_unavailable}
    end
  end

  def complete_transfer(_, _, _, _), do: {:error, :source_changed}

  defp release_destination(state, %{speech_to_speech: %{pid: pid}}) do
    with %{pid: ^pid} <- state.speech_to_speech_capability,
         %{speech_to_speech_capability: %{pid: ^pid, input_epoch: epoch}} = released
         when is_reference(epoch) <- release_sts(state) do
      {:ok, released}
    else
      _failed -> {:error, :destination_unavailable}
    end
  end

  defp release_destination(state, _no_sts), do: {:ok, state}

  defp reopen(state, source_epoch) do
    state = release_sts(state)

    case open_stt(state, source_epoch) do
      :ok -> {:ok, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  defp release_sts(%State{speech_to_speech_capability: nil} = state), do: state

  defp release_sts(%State{} = state) do
    epoch = make_ref()

    case SpeechToSpeech.release_input(state, epoch) do
      :ok ->
        binding = Map.put(state.speech_to_speech_capability, :input_epoch, epoch)
        SpeechToSpeech.Tools.redeliver_pending(%{state | speech_to_speech_capability: binding})

      {:error, _reason} ->
        SpeechToSpeech.stop(state)
    end
  catch
    :exit, _reason -> SpeechToSpeech.stop(state)
  end

  defp open_stt(%State{source_cutover: %{connection_id: connection_id}} = state, source_epoch) do
    case Map.get(state.connections, connection_id) do
      %{speech_to_text: %{ingress: ingress}} -> Ingress.open(ingress, source_epoch)
      _no_stt -> :ok
    end
  end

  defp retire_source_recognizer(%State{source_cutover: %{reason: :policy}} = state), do: state

  defp retire_source_recognizer(%State{source_cutover: %{connection_id: id}} = state),
    do: NativeInput.retire(id, state)

  defp close_inputs(connection) do
    stt_result =
      case Map.get(connection, :speech_to_text) do
        %{ingress: ingress} -> Ingress.close(ingress)
        _no_stt -> :ok
      end

    if stt_result == :ok,
      do: :ok,
      else: {:error, :input_close_failed}
  end

  defp close_inputs(state, connection) do
    with :ok <- close_inputs(connection),
         :ok <- close_sts_ingress(state) do
      :ok
    end
  end

  defp close_sts_ingress(%State{speech_to_speech_capability: %{ingress: ingress}})
       when is_pid(ingress),
       do: STSIngress.hold(ingress)

  defp close_sts_ingress(_state), do: :ok

  defp source_connection(
         %State{speech_to_speech_capability: %{connection_id: connection_id}} = state
       )
       when is_binary(connection_id) do
    case Map.fetch(state.connections, connection_id) do
      {:ok, connection} -> {:ok, connection_id, connection}
      :error -> {:error, :source_not_attached}
    end
  end

  defp source_connection(
         %State{speech_to_speech_recovery: %{connection_id: connection_id}} = state
       ) do
    case Map.fetch(state.connections, connection_id) do
      {:ok, connection} -> {:ok, connection_id, connection}
      :error -> {:error, :source_not_attached}
    end
  end

  defp source_connection(_state), do: {:error, :source_not_attached}

  defp stt_generation(%{speech_to_text: %{capability: capability}}) do
    case SpeechToText.input_binding(capability) do
      {:ok, %{allocation_generation: generation}} -> generation
      _not_ready -> nil
    end
  catch
    :exit, _reason -> nil
  end

  defp stt_generation(_connection), do: nil

  defp bind_observed_source(
         %State{
           source_cutover:
             %{connection_id: connection_id, old_stt_generation: old_generation} =
               cutover
         } = state
       ) do
    case Map.get(state.connections, connection_id) do
      %{speech_to_text: %{capability: capability}, participant_id: participant} ->
        with {:ok, binding} <- SpeechToText.input_binding(capability),
             true <- observed?(binding, old_generation, state.speech_to_text_runtime[participant]) do
          case STTAudioAdmission.bind_observed(state, connection_id, capability, binding) do
            :ok -> %{state | source_cutover: %{cutover | stt_ready?: true}}
            {:error, :stale_policy} -> %{state | source_cutover: %{cutover | stt_ready?: false}}
            _error -> fail(state, :fresh_stt_origin_unavailable)
          end
        else
          _not_fresh -> state
        end

      _no_stt ->
        state
    end
  catch
    :exit, _reason -> state
  end

  defp observed?(
         %{
           demanded?: false,
           allocation_generation: nil,
           status: :preparing,
           resource: %{policy_interval: interval}
         },
         _previous,
         _runtime
       )
       when is_integer(interval), do: true

  defp observed?(%{status: :ready, allocation_generation: generation}, old_generation, _runtime)
       when is_reference(generation), do: generation != old_generation

  defp observed?(
         %{
           reporting: :gap,
           allocation_generation: nil,
           resource: %{policy_interval: interval},
           retired_resource: %{policy_interval: interval}
         },
         _old_generation,
         %{reporting_only?: true}
       )
       when is_integer(interval), do: true

  defp observed?(_binding, _old_generation, _runtime), do: false

  defp valid_receipt?(
         %{
           attachment: attachment,
           token: token,
           receiver: receiver,
           old_epoch: old_epoch,
           held_epoch: held_epoch
         },
         cutover
       ) do
    attachment == cutover.attachment and token == cutover.token and is_pid(receiver) and
      is_reference(old_epoch) and is_reference(held_epoch) and old_epoch != held_epoch
  end

  defp valid_receipt?(_receipt, _cutover), do: false

  defp fail(%State{source_cutover: %{phase: :failed}} = state, _reason), do: state

  defp fail(
         %State{source_cutover: %{timer: timer, request_id: request_id} = cutover} = state,
         reason
       ) do
    if is_reference(timer), do: Process.cancel_timer(timer)

    if is_pid(Map.get(cutover, :policy_from)) do
      GenServer.reply(cutover.policy_from, {:error, reason})
    end

    # An ambiguous source result keeps both input lanes closed and retires the
    # STS allocation so no stale or unqualified audio can reach it.
    state = SpeechToSpeech.stop(state)

    %{
      state
      | source_cutover:
          cutover
          |> Map.put(:phase, :failed)
          |> Map.put(:failure, reason)
          |> Map.put(:late_request_id, request_id)
          |> Map.put(:request_id, nil)
    }
  end

  defp fail(state, _reason), do: state
end
