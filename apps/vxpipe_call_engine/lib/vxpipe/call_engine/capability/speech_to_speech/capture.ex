defmodule Vxpipe.CallEngine.Capability.SpeechToSpeech.Capture do
  @moduledoc "Keeps only the original agent-to-listener grant for an output clip."

  alias Vxpipe.CallEngine.Media.PlayoutClock
  alias Vxpipe.CallEngine.MediaPolicy.{Effective, Snapshot, SpeechToTextDemand}
  alias Vxpipe.CallEngine.Speech.{ClipRecognition, PlayedAudio}

  # Bound retention separately from PCM duration and the later job deadline.
  @capture_ms 35_000

  def open(output, state) do
    case origin(output, state) do
      nil ->
        output

      origin ->
        ClipRecognition.warm(state.agent_transcription)
        deadline = now() + @capture_ms
        buffer = PlayedAudio.open(origin, state.room_format.sample_rate, deadline)
        message = {:vxpipe_sts_capture_expired, output.sink_turn}
        timer = Process.send_after(self(), message, deadline, abs: true)

        Map.merge(output, %{
          capture: buffer,
          capture_timer: timer,
          stream_ref: nil,
          playout_clock: PlayoutClock.new(if(state.agent_transcription.streaming?, do: self()))
        })
    end
  end

  # The previous nonempty frame must have reached this sink before the
  # channel grants another audio credit. Never give a suffix the first
  # frame's position if the listener never started the prefix.
  def append(%{capture: %PlayedAudio{pcm: prior}} = output, state, pcm) do
    with true <- prior == <<>> or pcm == <<>> or PlayoutClock.continuous?(output.playout_clock),
         %PlayedAudio{} = audio <-
           PlayedAudio.append(output.capture, origin(output, state), pcm, now()) do
      clock =
        if prior == <<>> or pcm == <<>>,
          do: output.playout_clock,
          else: PlayoutClock.next(output.playout_clock)

      %{output | capture: audio, playout_clock: clock}
    else
      _ -> discard(output)
    end
  end

  def append(output, _, _), do: output

  def expire(%{active_output: %{sink_turn: turn, capture: _} = output} = state, turn),
    do: %{state | active_output: discard(output)}

  def expire(state, _turn), do: state

  def retire(%{active_output: output}), do: cancel(output)

  defp discard(output) do
    cancel(output)
    %{output | capture: :unavailable, capture_timer: nil}
  end

  defp cancel(%{capture_timer: timer}) when is_reference(timer) do
    Process.cancel_timer(timer)
    :ok
  end

  defp cancel(_), do: :ok

  def recheck(%{active_output: %{capture: _} = output} = state),
    do: %{state | active_output: append(output, state, <<>>)}

  def recheck(state), do: state

  def progress(%{active_output: %{capture: %PlayedAudio{} = buffer} = output} = state, ms, offset) do
    if PlayoutClock.continuous?(output.playout_clock) do
      PlayedAudio.delta(buffer, origin(output, state), ms, offset, now())
    else
      :unavailable
    end
  end

  def progress(_, _, _), do: :unavailable

  def played(
        %{
          sink: sink,
          active_output:
            %{output: %{ref: ref}, sink_turn: turn, capture: buffer, playout_clock: clock} =
              output
        } = state,
        {:ok, {sink, turn, ref, clock}, ms}
      ) do
    if PlayoutClock.continuous?(output.playout_clock),
      do: PlayedAudio.played(buffer, origin(output, state), {:ok, ms}, now()),
      else: :unavailable
  end

  def played(%{active_output: %{capture: _}}, _), do: :unavailable
  def played(_, _), do: nil

  defp origin(
         output,
         %{
           descriptor: %{output_transcript?: false},
           held?: false,
           agent_transcription: %ClipRecognition{descriptor: %{format: %{sample_rate: rate}}},
           room_format: %{sample_rate: rate},
           agent_id: agent,
           human_id: listener,
           policy: policy,
           input_policy: %Snapshot{effective: policy} = snapshot,
           frame_identity: %{connection_id: connection} = identity
         } = state
       ) do
    transcript = Snapshot.interval(snapshot, :speech_to_text, agent)

    if transcript == output.transcript_interval and
         Map.get(identity, :participant_id, listener) == listener and
         MapSet.member?(snapshot.present_participant_ids, listener) and
         SpeechToTextDemand.required?(snapshot, agent) and
         Effective.audio_route_permitted?(policy, agent, listener) do
      %{
        activation: state.activation_id,
        agent: agent,
        listener: listener,
        connection: connection,
        sink: state.sink,
        generation: state.output_generation,
        sequence: output.owner_sequence,
        output: output.output.ref,
        turn: output.provider_turn,
        frame: identity,
        correlation: output.sink_turn,
        audio_interval: Snapshot.interval(snapshot, :audio_input, agent),
        listener_interval: Snapshot.interval(snapshot, :audio_output, listener),
        transcript_interval: transcript
      }
    end
  end

  defp origin(_, _), do: nil

  defp now, do: System.monotonic_time(:millisecond)
end
