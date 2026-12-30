defmodule Vxpipe.CallEngine.RoomAuthority.ParticipantTransfer.MediaRelease do
  @moduledoc """
  Complete a transfer only after transport release and, for a controlled
  microphone, verification of the same media graph after the arm response.
  A failure after release is terminal. No stage releases an adapter twice.
  """

  alias Vxpipe.CallEngine.MediaPolicy.Authority
  alias Vxpipe.CallEngine.RoomAuthority.{ReadinessBinding, STSSourceCutover, SpeechToSpeech}
  alias Vxpipe.CallEngine.RoomAuthority.ParticipantTransfer.{Pending, Phase}

  def check(:release, %{handoff: %{stage: :releasing} = handoff} = pending, ready, state)
      when not is_map_key(handoff, :source_token) do
    with :ok <- validate(pending, ready, state) do
      state = record_generation(state, ready)

      case ready.release_inventory.binding.source_hold do
        nil ->
          {:ready, state}

        {id, token} when id == pending.request.connection_id ->
          handoff = Map.merge(handoff, %{ready: ready, source_token: token})
          state = %{state | pending_participant_transfer: %{pending | handoff: handoff}}
          {:waiting, resume(SpeechToSpeech.release(state))}

        _invalid ->
          :failed
      end
    end
  end

  def check(
        :verify_source,
        %{
          handoff: %{stage: :releasing, ready: ready, source_token: token, verifying_epoch: epoch}
        } = pending,
        ready,
        state
      ) do
    with :ok <- validate(pending, ready, state),
         {:ok, state} <-
           STSSourceCutover.complete_transfer(state, token, epoch, pending.preparation) do
      {:ready, state}
    end
  end

  def check(_stage, _pending, _ready, _state), do: :failed

  def resume(
        %{
          pending_participant_transfer:
            %Pending{
              handoff: %{stage: :releasing, source_token: token} = handoff
            } = pending
        } = state
      )
      when not is_map_key(handoff, :failure) and not is_map_key(handoff, :verifying_epoch) do
    case state.source_cutover do
      %{token: ^token, phase: :arming} ->
        state

      %{token: ^token, phase: :held} ->
        state

      %{token: ^token, phase: :armed, active_epoch: epoch} ->
        :ok = Phase.handoff(pending.task.pid, :verify_source, handoff.ready)

        put_in(
          state.pending_participant_transfer.handoff,
          Map.put(handoff, :verifying_epoch, epoch)
        )

      _failed ->
        send(
          self(),
          {:vxpipe_transfer_handoff_result, pending.task.ref, :verify_source,
           {:error, :arm_failed}}
        )

        put_in(
          state.pending_participant_transfer.handoff,
          Map.put(handoff, :failure, :destination_media_unavailable)
        )
    end
  end

  def resume(state), do: state

  def record_generation(state, released) do
    connections =
      Enum.reduce(released.connections, state.connections, fn {id, _binding}, connections ->
        Map.update!(connections, id, &Map.put(&1, :output_generation, released.scope.generation))
      end)

    %{state | connections: connections}
  end

  defp validate(pending, ready, state) do
    with true <- System.monotonic_time(:millisecond) < pending.deadline_ms,
         {:ok, current} <- ReadinessBinding.capture(state),
         true <- current == ready.release_inventory.binding do
      Authority.validate_candidate(
        state.media_policy_authority,
        ready.release_inventory.candidate
      )
    else
      _changed -> {:error, :handoff_changed}
    end
  catch
    :exit, _reason -> {:error, :handoff_unavailable}
  end
end
