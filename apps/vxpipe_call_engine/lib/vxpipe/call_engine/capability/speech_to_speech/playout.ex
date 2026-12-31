defmodule Vxpipe.CallEngine.Capability.SpeechToSpeech.Playout do
  @moduledoc """
  Produces the exact frame sent to the listener before any room mixing.
  A completed receipt and the matching grant select the playable prefix.
  """
  alias Vxpipe.CallEngine.Capability.SpeechToSpeech.Capture
  alias Vxpipe.CallEngine.Media.{AudioOutputFrame, OutputSink, PCMResampler, PlaybackDownsampler}
  alias Vxpipe.CallEngine.Speech.{Audio, Playback}

  # A local playback attempt owns its own correlation, including on a
  # listener replacement that retains the provider response handle.
  def open(output, state) do
    output
    |> Map.put(:sink_turn, inspect(make_ref()))
    |> Capture.open(state)
  end

  defdelegate recheck(state), to: Capture
  defdelegate played(state, receipt), to: Capture
  defdelegate expire(state, turn), to: Capture
  defdelegate retire(state), to: Capture

  # Retain the identity checked by the sink across the receipt handoff.
  def interrupt(sink, output) do
    case interrupted(sink, output) do
      {:ok, ms} -> receipt(sink, output, ms)
      :unknown -> :unknown
    end
  end

  def receipt(sink, %{output: %{ref: ref}, sink_turn: turn} = output, ms)
      when is_integer(ms) and ms >= 0,
      do: {:ok, {sink, turn, ref, Map.get(output, :playout_clock)}, ms}

  def receipt(_, _, _), do: :unknown

  defp interrupted(_sink, %{playback_done?: true, played_ms: played})
       when is_integer(played) and played >= 0,
       do: Playback.receipt(played)

  defp interrupted(sink, %{sink_turn: turn}) do
    case OutputSink.interrupt(sink, turn, self()) do
      {:ok, played} ->
        Playback.receipt(played)

      _unconfirmed ->
        # A sink may complete the exact turn before handling the call
        # or going down. No other local receipt establishes its duration.
        receive do
          {:vxpipe_audio_playback, ^sink, ^turn, {:completed, played}}
          when is_integer(played) and played >= 0 ->
            Playback.receipt(played)
        after
          0 -> :unknown
        end
    end
  end

  def frame(output, %Audio{payload: payload} = audio, state) do
    {pcm, timestamp, filter} =
      if state.descriptor.format.sample_rate == 24_000 and state.room_format.sample_rate == 16_000 do
        PlaybackDownsampler.push(output.filter || PlaybackDownsampler.new(), payload)
      else
        {pcm, timestamp} =
          PCMResampler.resample(
            payload,
            output.input_samples,
            state.descriptor.format.sample_rate,
            state.room_format.sample_rate
          )

        {pcm, timestamp, nil}
      end

    updated = %{
      output
      | input_samples: output.input_samples + div(byte_size(audio.payload), 2),
        filter: filter
    }

    frame = playout_frame(output, pcm, timestamp, state)

    _ =
      Vxpipe.CallEngine.Diagnostics.ProbeCapture.reply(
        frame,
        payload,
        state.descriptor.format.sample_rate
      )

    capture_frame(frame, updated, state)
  end

  defp playout_frame(output, payload, timestamp, state) do
    format = state.descriptor.format
    identity = state.frame_identity

    struct!(AudioOutputFrame, %{
      tenant_id: Map.get(identity, :tenant_id, "tenant"),
      room_id: Map.get(identity, :room_id, "room"),
      incarnation_id: Map.get(identity, :incarnation_id, "incarnation"),
      participant_id: state.agent_id,
      connection_id: Map.get(identity, :connection_id, "connection"),
      command_id: Map.get(identity, :command_id, "command"),
      correlation_id: output.sink_turn,
      source_frame: {output.output.ref, div(timestamp, state.room_format.frame_samples)},
      codec: format.encoding,
      sample_rate: state.room_format.sample_rate,
      channels: format.channels,
      byte_order: format.byte_order,
      payload: payload,
      audio_scope: :conversation,
      origin: :participant,
      output_generation: state.output_generation,
      reply_to: self()
    })
  end

  def tail(%{active_output: %{filter: %PlaybackDownsampler{} = filter} = output} = state) do
    case PlaybackDownsampler.finish(filter) do
      {<<>>, _} ->
        :empty

      {pcm, timestamp} ->
        frame = playout_frame(output, pcm, timestamp, state)
        _ = Vxpipe.CallEngine.Diagnostics.ProbeCapture.filtered_tail(frame)
        capture_frame(frame, output, state)
    end
  end

  def tail(_state), do: :empty

  defp capture_frame(frame, output, state) do
    updated = Capture.append(output, state, frame.payload)
    frame = %{frame | playout_clock: Map.get(updated, :playout_clock)}
    {frame, %{state | active_output: updated}}
  end
end
