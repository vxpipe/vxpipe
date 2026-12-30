defmodule Vxpipe.Gateway.Media.HandoffGate do
  @moduledoc false

  alias Vxpipe.CallEngine.EntryHandoff
  alias Vxpipe.CallEngine.Media.{Ingress, OutputSink}
  alias Vxpipe.CallEngine.RoomAuthority.ParticipantTransfer.Phase
  alias Vxpipe.Gateway.Media.{RoomAudioEgress, STSInput}

  @doc false
  def successor?(primary, backup, prior, next),
    do: not is_nil(primary) and primary == backup and next > prior

  def pending(state, authority, attempt_id, output) do
    if Map.get(state, :handoff_gate) do
      {:ok, state}
    else
      # A new output starts at generation zero. Hold it before negotiation/input
      # can run; the handoff worker later installs the attempt's actual generation.
      with :ok <- OutputSink.hold(output, 1) do
        gate = %{
          scope: %{attempt_id: attempt_id},
          monitor: Process.monitor(authority),
          held?: true,
          pending?: true
        }

        {:ok, Map.put(state, :handoff_gate, gate)}
      end
    end
  end

  @doc false
  def retry?(reason, now, deadline),
    do: reason in [:output_not_ready, :clearing] and now < deadline

  def hold(binding, scope), do: await_gate(binding, scope, :hold)
  def recover(binding, scope), do: await_gate(binding, scope, :recover)

  # A previous wait player can still be clearing its output when its successor
  # arrives. Revalidate the phase and the connection on every attempt.
  defp await_gate(binding, scope, action) do
    with :ok <- check_deadline(scope),
         :ok <- request(binding, {action, scope}),
         :ok <- check_deadline(scope),
         :ok <- hold_output(binding, scope) do
      check_deadline(scope)
    else
      {:error, reason} = error ->
        now = System.monotonic_time(:millisecond)

        if retry?(reason, now, scope.deadline_ms) do
          receive do
          after
            min(10, scope.deadline_ms - now) -> await_gate(binding, scope, action)
          end
        else
          error
        end
    end
  end

  defp check_deadline(scope) do
    if System.monotonic_time(:millisecond) < scope.deadline_ms,
      do: :ok,
      else: {:error, :deadline_elapsed}
  end

  defp hold_output(binding, scope) do
    if binding.attachment.admission == :main and is_pid(binding.room_output),
      do: RoomAudioEgress.hold(binding.room_output, scope.generation),
      else: OutputSink.hold(binding.output, scope.generation)
  end

  def release(binding, scope, demand) do
    result =
      if Keyword.fetch!(demand, :room_output?),
        do: RoomAudioEgress.release(binding.room_output, scope.generation),
        else: OutputSink.release(binding.output, scope.generation)

    scope =
      scope
      |> Map.put(:speech_to_speech?, Keyword.get(demand, :speech_to_speech?, false))
      |> Map.put(:source_hold_token, Keyword.get(demand, :source_hold_token))

    with :ok <- result, do: request(binding, {:release, scope})
  end

  def adopt(binding, scope), do: request(binding, {:adopt, scope})

  def control(action, scope, caller, state, receipt \\ nil) do
    with {:ok, phase} <- Phase.scope(scope.owner),
         true <- phase.attempt_id == scope.attempt_id and phase.deadline_ms == scope.deadline_ms,
         true <- phase.incarnation_id == state.attach_command.incarnation_id,
         true <-
           match?(%Task{pid: ^caller}, Map.get(phase, :worker)) or
             (action == :hold and match?(%Task{pid: ^caller}, Map.get(phase, :preparer))),
         true <- scope.deadline_ms > System.monotonic_time(:millisecond) do
      if action == :release,
        do: release_control(scope, state, receipt),
        else: apply_control(action, scope, phase, state)
    else
      _invalid -> {:error, :stale_handoff}
    end
  end

  defp apply_control(:hold, scope, phase, state) do
    case Map.get(state, :handoff_gate) do
      nil ->
        gate = %{
          scope: scope,
          monitor: Process.monitor(phase.authority),
          held?: true,
          primary: entry_key(phase, :primary)
        }

        {:ok, Map.put(state, :handoff_gate, gate)}

      %{scope: ^scope, held?: true} ->
        {:ok, state}

      %{pending?: true, scope: %{attempt_id: attempt}, monitor: monitor}
      when attempt == scope.attempt_id ->
        Process.demonitor(monitor, [:flush])
        apply_control(:hold, scope, phase, Map.put(state, :handoff_gate, nil))

      %{held?: true, primary: primary, scope: %{generation: prior}} = gate ->
        # The room has already confirmed release. Keep the caller closed and
        # monitored while the new generation clears the primary wait audio.
        if successor?(primary, entry_key(phase, :backup), prior, scope.generation) do
          {:ok, %{state | handoff_gate: %{gate | scope: scope, primary: nil}}}
        else
          {:error, :stale_handoff}
        end

      _other ->
        {:error, :stale_handoff}
    end
  end

  defp apply_control(:recover, scope, %{stage: :recover} = phase, state) do
    case Map.get(state, :handoff_gate) do
      %{scope: %{attempt_id: attempt}, monitor: monitor} when attempt == scope.attempt_id ->
        Process.demonitor(monitor, [:flush])
        apply_control(:hold, scope, phase, %{state | handoff_gate: nil})

      nil ->
        apply_control(:hold, scope, phase, state)

      _stale ->
        {:error, :stale_handoff}
    end
  end

  defp apply_control(:adopt, scope, _phase, %{handoff_gate: %{scope: scope, held?: true}} = state) do
    attachment = %{
      state.attachment
      | admission: :main,
        transfer_attempt_id: nil,
        room_audio_input_mode: :enabled,
        room_audio_output_mode: state.private_media.output_mode
    }

    with :ok <- GenServer.call(state.room_audio_ingress, {:adopt_attachment, attachment}, 1_000),
         :ok <- GenServer.call(state.room_audio_egress, {:adopt_attachment, attachment}, 1_000) do
      {:ok, %{state | attachment: attachment}}
    end
  end

  defp apply_control(_action, _scope, _phase, _state), do: {:error, :stale_handoff}

  defp release_control(scope, %{handoff_gate: %{scope: held} = gate} = state, receipt) do
    with {token, scope} <- Map.pop(scope, :source_hold_token),
         {required?, ^held} when is_boolean(required?) <- Map.pop(scope, :speech_to_speech?),
         :ok <- confirm_hold(state.attachment, token, receipt),
         {:ok, sts_input} <- STSInput.release_handoff(state, required?),
         :ok <- open_speech_ingress(state.attachment, token) do
      Process.demonitor(gate.monitor, [:flush])
      {:ok, %{state | handoff_gate: nil, sts_input: sts_input}}
    else
      {:error, _reason} = error -> error
      _stale -> {:error, :stale_handoff}
    end
  end

  defp release_control(_, _, _), do: {:error, :stale_handoff}

  defp entry_key(
         %{
           authority: authority,
           audience_request: %{
             correlation_id: correlation,
             trigger: %EntryHandoff{attempt: token, activation_id: activation, reason: reason}
           }
         },
         role
       )
       when is_reference(token) and is_binary(activation) and is_binary(correlation) do
    case {role, reason} do
      {:primary, value} when value in [:opening_completed, :key_wait_elapsed] ->
        {authority, activation, correlation}

      {:backup, :primary_failed} ->
        {authority, activation, correlation}

      _ ->
        nil
    end
  end

  defp entry_key(_, _), do: nil

  # Transport release permits the room to arm. A fresh replacement ingress
  # must also stay closed, even though it has no pending epoch of its own.
  defp confirm_hold(_attachment, nil, nil), do: :ok

  defp confirm_hold(%{room_monitor: ref, media_ingress: ingress}, expected, %{
         attachment: attachment,
         token: token,
         receiver: receiver,
         old_epoch: old,
         held_epoch: held
       })
       when is_reference(ref) and is_reference(token) and
              is_pid(receiver) and is_reference(old) and is_reference(held) and old != held do
    if deferred_open?(expected, token, ref == attachment),
      do: verify_ingress(ingress),
      else: {:error, :source_epoch_required}
  end

  defp confirm_hold(_, _, _), do: {:error, :source_epoch_required}

  defp verify_ingress(nil), do: :ok
  defp verify_ingress(ingress), do: Ingress.confirm_source_hold(ingress)

  defp open_speech_ingress(%{media_ingress: nil}, _token), do: :ok
  defp open_speech_ingress(attachment, nil), do: Ingress.open(attachment.media_ingress)
  defp open_speech_ingress(_attachment, _token), do: :ok

  @doc false
  def deferred_open?(expected, actual, attached?),
    do: not is_nil(expected) and expected == actual and attached?

  defp request(binding, {action, scope}),
    do: GenServer.call(binding.instance, {:vxpipe_handoff_gate, action, scope}, 1_000)
end
