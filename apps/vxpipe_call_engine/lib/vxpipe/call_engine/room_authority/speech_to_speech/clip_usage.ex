defmodule Vxpipe.CallEngine.RoomAuthority.SpeechToSpeech.ClipUsage do
  @moduledoc """
  Attributes finite recognition to the original agent activation. Only
  accepted samples can start the attempt. Provider windows are independent.
  The room owns the attempt through retirement of both output and agent.
  """
  alias Vxpipe.CallEngine.Id
  alias Vxpipe.CallEngine.Provider.SpeechToText.Signal
  alias Vxpipe.CallEngine.RoomAuthority.UsageObservations
  alias Vxpipe.CallEngine.Speech.ClipPermit
  alias Vxpipe.CallEngine.Usage.SpeechToTextSession

  def new(state) do
    runtime = state.speech_to_speech_runtime

    identity = %{
      tenant_id: state.snapshot.tenant_id,
      room_id: state.snapshot.room_id,
      incarnation_id: state.snapshot.incarnation_id,
      participant_id: runtime.participant_id
    }

    SpeechToTextSession.start(
      identity,
      Id.generate(:stt_attempt),
      Id.generate(:speech_service_interval),
      runtime.call_id,
      runtime.activation_id,
      runtime.agent_transcription.usage_provider
    )
  end

  def window(state, key, seq, ms, request)
      when is_reference(key) and is_integer(seq) and seq > 0 and is_integer(ms) and ms >= 0 do
    with %{permit: permit, usage: usage} = entry <-
           Enum.find(state.agent_clips, &(&1.permit.key == key)),
         true <- ClipPermit.samples(permit) > 0 do
      {next, observations} =
        SpeechToTextSession.observe_window(
          usage,
          seq,
          ms,
          request,
          DateTime.utc_now(:millisecond)
        )

      state = UsageObservations.record_clip(state, key, observations)

      %{
        state
        | agent_clips:
            Enum.map(state.agent_clips, fn
              ^entry -> %{entry | usage: next}
              other -> other
            end)
      }
    else
      _ -> state
    end
  end

  def window(state, _, _, _, _), do: state

  # Durations on native finals are fallback evidence. A provider emitting
  # its own disjoint recognition windows has already accounted for them.
  # Keep bounded metadata only, never partial text.
  def segment(state, key, seq, ms, request)
      when is_reference(key) and is_integer(seq) and seq > 0 do
    clips =
      Enum.map(state.agent_clips, fn
        %{permit: %{key: ^key} = permit, usage: %{terminal?: false}, segments: segments} = entry
        when length(segments) < 64 ->
          if ClipPermit.samples(permit) > 0 and newer?(segments, seq) do
            %{entry | segments: [{seq, ms, request} | segments]}
          else
            entry
          end

        other ->
          other
      end)

    %{state | agent_clips: clips}
  end

  def segment(state, _, _, _, _), do: state

  defp newer?([], _sequence), do: true
  defp newer?([{last, _, _} | _], sequence), do: sequence > last

  # Live calls never block here. On forced retirement the room can no
  # longer handle ordinary callbacks. Bound the outstanding acknowledgement
  # by both the original deadline and a small part of the dialer budget.
  def collect(state, permit, retiring?) do
    now = System.monotonic_time(:millisecond)
    deadline = if retiring?, do: min(now + 50, permit.grant.deadline), else: now
    collect(state, permit, deadline, 128)
  end

  defp collect(state, _, _, 0), do: state

  defp collect(state, %{key: key} = permit, deadline, left) do
    wait =
      if ClipPermit.delivering?(permit),
        do: max(0, deadline - System.monotonic_time(:millisecond)),
        else: 0

    receive do
      {:vxpipe_sts_clip_window, ^key, seq, ms, request} ->
        collect(window(state, key, seq, ms, request), permit, deadline, left - 1)

      {:vxpipe_sts_clip_segment, ^key, seq, ms, request} ->
        collect(segment(state, key, seq, ms, request), permit, deadline, left - 1)

      {:vxpipe_sts_clip_released, ^key} ->
        collect(state, permit, deadline, left - 1)
    after
      wait -> state
    end
  end

  # Only the head of the spoken queue can close. Look up its latest
  # windows and segments by key, then invalidate the source after metering.
  def finish(
        %{
          agent_clips: [
            %{
              permit: %{key: key} = permit,
              status: status,
              usage: %{terminal?: false} = usage,
              segments: segments
            } = entry
            | rest
          ]
        } = state,
        key,
        save?
      )
      when is_reference(key) and status != :pending do
    now = DateTime.utc_now(:millisecond)
    {usage, start} = SpeechToTextSession.accept_samples(usage, ClipPermit.samples(permit), now)
    {usage, finals} = finals(usage, segments, retained(status, save?), now)
    {closed, terminal} = SpeechToTextSession.finish(usage, entry.outcome || outcome(status), now)
    state = UsageObservations.record_clip(state, key, start ++ finals ++ terminal)
    %{state | agent_clips: [%{entry | usage: closed} | rest]}
  end

  def finish(state, _, _), do: state

  defp retained({:ok, text}, true), do: text
  defp retained(_, _), do: nil

  defp finals(%{submitted_samples: 0} = usage, _, _, _), do: {usage, []}

  defp finals(usage, segments, text, now) do
    last = length(segments)

    segments
    |> Enum.reverse()
    |> Enum.with_index(1)
    |> Enum.reduce({usage, []}, fn {{sequence, ms, id}, index}, {current, acc} ->
      signal = %Signal{
        kind: :turn_ended,
        provider_sequence: sequence,
        provider_turn_index: index,
        request_id: id,
        text: if(index == last, do: text),
        audio_duration_ms: if(usage.last_window_sequence < 0, do: ms)
      }

      {updated, observations} =
        SpeechToTextSession.observe_signal(current, signal, is_binary(signal.text), now)

      {updated, acc ++ observations}
    end)
  end

  defp outcome({:ok, _}), do: :succeeded
  defp outcome({:error, reason}) when reason in [:revoked, :cancelled], do: :cancelled
  defp outcome(_), do: :failed
end
