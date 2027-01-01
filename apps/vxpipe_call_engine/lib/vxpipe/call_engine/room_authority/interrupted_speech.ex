defmodule Vxpipe.CallEngine.RoomAuthority.InterruptedSpeech do
  @moduledoc false

  alias Vxpipe.CallEngine.Archive.Recorder
  alias Vxpipe.CallEngine.RoomAuthority.{EventPublisher, OutputHistory, State, TurnState}

  def partial(
        %{text_to_speech_capability: %{pid: capability}} = state,
        capability,
        %Vxpipe.CallEngine.TextToSpeechRequest{} = request,
        {:cut, text, :playback} = cut
      )
      when is_binary(text) and text != "" do
    if String.starts_with?(request.text, text),
      do: capture(state, [{request, 0, cut}]),
      else: state
  end

  def partial(state, _, _, _), do: state

  # Only the playing utterance can be waiting on a provider. Queued utterances
  # have no playback. The coordinator already queues inference behind settlement.
  @receipt_timeout 350
  @archive_window 5_000

  def capture(state, [{request, _ms, evidence} | _]) do
    if request in TurnState.speech_targets(state, request) and current?(state, request) do
      capture(state, request, evidence)
    else
      state
    end
  end

  def capture(state, _), do: state

  defp capture(state, request, {:pending, ref}),
    do: capture(state, request, {:pending, ref, :no_cut})

  defp capture(state, request, {:pending, ref, fallback}) do
    state = expire_previous(state)
    pid = state.text_to_speech_capability.pid
    message = {:vxpipe_tts_receipt, pid, ref, :history_timeout}

    pending = %{
      fallback: fallback,
      ref: ref,
      pid: pid,
      request: request,
      turn: TurnState.get(state, request),
      activation: Recorder.participant_activation(state.archive_recorder, request.participant_id),
      coordinator: state.text_capability.pid,
      timer: Process.send_after(self(), message, @receipt_timeout)
    }

    %{state | interrupted_speech: pending}
  end

  defp capture(state, request, evidence), do: apply_cut(state, request, evidence)

  defp expire_previous(%{interrupted_speech: nil} = state), do: state

  defp expire_previous(%{interrupted_speech: pending} = state),
    do: resolve(state, pending.pid, pending.ref, :no_cut)

  def settle(%{interrupted_speech: %{turn: %{command: command}}}, command), do: :pending
  def settle(state, command), do: OutputHistory.settle(state, command)

  # Finish inference settlement once. A slow provider can still correct the
  # retained transcript while its cancellation is in flight.
  def resolve(
        %{interrupted_speech: %{ref: ref, pid: pid, turn: nil}} = state,
        pid,
        ref,
        :history_timeout
      ),
      do: state

  def resolve(
        %{interrupted_speech: %{ref: ref, pid: pid} = pending} = state,
        pid,
        ref,
        :history_timeout
      ) do
    settled = resolve(state, pid, ref, :no_cut)
    timer = Process.send_after(self(), {:vxpipe_tts_receipt, pid, ref, :no_cut}, @archive_window)
    %{settled | interrupted_speech: %{pending | turn: nil, timer: timer}}
  end

  def resolve(%{interrupted_speech: %{ref: ref, pid: pid} = pending} = state, pid, ref, result) do
    Process.cancel_timer(pending.timer)
    state = %{state | interrupted_speech: nil}

    current_coordinator? =
      match?(%{pid: coordinator} when coordinator == pending.coordinator, state.text_capability)

    result =
      cond do
        not current_coordinator? or not valid_pending?(state, pending) -> :no_cut
        pending.turn != nil and result == :no_cut -> pending.fallback
        is_nil(pending.turn) and result == pending.fallback -> :no_cut
        true -> result
      end

    cond do
      is_nil(pending.turn) ->
        archive(state, pending.request, result)

      current_coordinator? ->
        snapshot =
          state
          |> TurnState.replace(pending.request, pending.turn)
          |> apply_cut(pending.request, result)

        _ = OutputHistory.settle(snapshot, pending.turn.command)
        %{state | archive_recorder: snapshot.archive_recorder}

      true ->
        state
    end
  end

  def resolve(state, _, _, _), do: state

  defp valid_pending?(state, %{pid: pid, request: request, activation: activation}) do
    match?(%{pid: ^pid}, state.text_to_speech_capability) and
      activation ==
        Recorder.participant_activation(state.archive_recorder, request.participant_id) and
      current?(state, request)
  end

  defp current?(state, request) do
    connection = Map.get(state.connections, request.connection_id)

    connection != nil and connection.output_sink == request.output_sink and
      connection.participant_id == request.source_participant_id and
      Map.get(connection, :output_generation, 0) == request.output_generation and
      not State.conversation_held?(state, request.source_participant_id) and
      EventPublisher.transcript_source_policy(state, request.participant_id) ==
        request.source_policy
  end

  defp apply_cut(state, request, {:cut, text, _} = result) do
    state = archive(state, request, result)
    if text == "", do: state, else: OutputHistory.partial(state, request, request.output_id, text)
  end

  defp apply_cut(state, _, :no_cut), do: state

  defp archive(state, request, {:cut, text, basis}) do
    %{
      state
      | archive_recorder:
          Recorder.interrupted_output(state.archive_recorder, request, text, basis)
    }
  end

  defp archive(state, _, :no_cut), do: state
end
