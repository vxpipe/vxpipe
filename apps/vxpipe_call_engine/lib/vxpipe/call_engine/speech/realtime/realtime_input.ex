defmodule Vxpipe.CallEngine.Speech.Realtime.RealtimeInput do
  @moduledoc "Orders live audio, explicit caller text and private continuations around server VAD."
  alias Vxpipe.CallEngine.Speech.InputSignal
  alias Vxpipe.CallEngine.Speech.Realtime.Protocol, as: Realtime

  def audio(state, context, pcm) do
    with true <- not explicit_waiting?(state) and not queued_input?(state),
         {:ok, tail} <- send_audio(state, pcm, state.codec.audio_frame_bytes()) do
      state = %{
        state
        | context: context,
          audio_pending?: true,
          audio_tail: tail,
          audio_serial: state.audio_serial + 1
      }

      if InputSignal.quiet?(pcm),
        do: {:reply, :ok, state},
        else: {:reply, :ok, InputSignal.track(%{state | signal_serial: state.audio_serial})}
    else
      false -> {:reply, {:error, :busy}, state}
      {:error, :invalid_audio} -> {:reply, {:error, :invalid_audio}, state}
      _failure -> {:stop, {:shutdown, :session_failed}, {:error, :session_failed}, state}
    end
  end

  defp send_audio(state, pcm, nil) do
    with :ok <- send_frame(state, pcm), do: {:ok, <<>>}
  end

  defp send_audio(state, pcm, size)
       when is_binary(pcm) and byte_size(pcm) in 2..65_536 and rem(byte_size(pcm), 2) == 0,
       do: send_frames(state, state.audio_tail <> pcm, size)

  defp send_audio(_, _, _), do: {:error, :invalid_audio}

  defp send_frames(_state, bytes, size) when byte_size(bytes) < size,
    do: {:ok, :binary.copy(bytes)}

  defp send_frames(state, bytes, size) do
    <<frame::binary-size(^size), rest::binary>> = bytes
    with :ok <- send_frame(state, frame), do: send_frames(state, rest, size)
  end

  defp send_frame(state, pcm) do
    with {:ok, message} <- Realtime.audio(pcm),
         do: state.wire_module.send_control(state.wire, message)
  end

  def continuation(true, true, false, false), do: :server
  def continuation(false, true, false, false), do: :client
  def continuation(_, _, _, _), do: :none

  def expect_continuation(%{native_origin: nil, active: nil} = state, response) do
    parent =
      if response.announced?, do: response.turn, else: response.parent_turn || response.turn

    origin = %{context: response.result_context, turn: parent, cancelled?: false}
    {:ok, %{state | native_origin: origin}}
  end

  def expect_continuation(_, _), do: {:error, :ambiguous_continuation}

  def cancel_continuation(%{native_origin: %{turn: turn, cancelled?: _} = origin} = state, turn),
    do: %{state | native_origin: %{origin | cancelled?: true}}

  def cancel_continuation(state, _turn), do: state

  def caller_origin(%{native_origin: %{cancelled?: _} = pending}, _caller), do: pending

  def caller_origin(state, caller) do
    if explicit_allowed?(state), do: %{context: caller.context, turn: caller.turn}
  end

  def explicit_allowed?(state) do
    not state.codec.automatic_continuation?() or
      (state.active == nil and map_size(state.tools) == 0 and state.native_origin == nil)
  end

  def accept_input?(:text, state),
    do: explicit_allowed?(state) and not state.audio_pending? and map_size(state.responses) < 16

  # Allow server VAD to classify buffered signal before resuming. Digital
  # silence does not keep a reply waiting. An actual onset gates the entire
  # utterance until both its endpoint and final transcript have arrived.
  def accept_input?(:platform_event, state) do
    InputSignal.ready?(state) and map_size(state.responses) == 0 and map_size(state.tools) == 0
  end

  defp explicit_waiting?(%{active: nil}), do: false
  defp explicit_waiting?(state), do: is_nil(Map.fetch!(state.responses, state.active).id)

  defp queued_input?(state),
    do: Enum.any?(state.queue, &(not Map.fetch!(state.responses, &1).continuation?))
end
