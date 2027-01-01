defmodule Vxpipe.CallEngine.Capability.SpeechToSpeech.Clips do
  @moduledoc "Keeps short-lived PCM at the owning agent while authorizing its use with the room."
  alias Vxpipe.CallEngine.Capability.SpeechToSpeech.{Capture, Playout}
  alias Vxpipe.CallEngine.Media.PlayoutClock

  alias Vxpipe.CallEngine.Speech.{
    ClipAdmission,
    ClipGrant,
    ClipJob,
    ClipLifetime,
    ClipPermit,
    ClipRecognition
  }

  def interrupted(%{agent_transcription: binding} = state, receipt, source)
      when not is_nil(binding) do
    offer(state, receipt, source)
  end

  def interrupted(state, _, _), do: state

  def offer(state, receipt), do: offer(state, receipt, :completed)

  # A sink reports only cumulative progress. Coalesced or duplicate notices
  # cannot resubmit a sample, and a late notice cannot select a new turn.
  def progress(
        %{
          active_output: %{playout_clock: %{accepted: counter} = clock},
          agent_transcription: %{streaming?: true}
        } = state,
        counter
      ) do
    case PlayoutClock.confirmed_ms(clock) do
      ms when is_integer(ms) and ms > 0 -> stream(state, ms, false)
      _ -> state
    end
  end

  def progress(state, _), do: state

  defp offer(
         %{agent_transcription: %{streaming?: true}, active_output: output} = state,
         receipt,
         source
       ) do
    case disposition(Map.has_key?(output, :capture), receipt, source) do
      :played ->
        {:ok, _, ms} = receipt

        if receipt == Playout.receipt(state.sink, output, ms) and
             ms >= PlayoutClock.confirmed_ms(output.playout_clock),
           do: stream(state, ms, true),
           else: stop_stream(state, :unknown_playback)

      reason ->
        stop_stream(state, reason)
    end
  end

  defp offer(state, receipt, source) do
    case disposition(Map.has_key?(state.active_output, :capture), receipt, source) do
      :played -> request(state, receipt)
      reason -> skipped(state, reason)
    end
  end

  @doc false
  def disposition(false, _, _), do: :not_requested
  def disposition(true, {:ok, _, 0}, _), do: :silent
  def disposition(true, :unknown, _), do: :unknown_playback
  def disposition(true, _, :hold), do: :revoked
  def disposition(true, {:ok, _, ms}, _) when is_integer(ms) and ms > 0, do: :played
  def disposition(_, _, _), do: :unknown_playback

  defp stop_stream(%{active_output: %{stream_ref: ref}} = state, reason) when is_reference(ref),
    do: fail(state, ref, reason)

  defp stop_stream(state, reason), do: skipped(state, reason)

  defp stream(%{active_output: %{stream_ref: nil} = output} = state, ms, final?) do
    case Capture.progress(state, ms, 0) do
      {:ok, pcm} when map_size(state.clips) < 3 ->
        buffer = output.capture
        grant = ClipGrant.open(buffer.origin, ms, buffer.deadline)
        state = %{state | active_output: %{output | stream_ref: grant.ref}}
        register(state, grant, pcm, final?)

      {:ok, _} ->
        skipped(%{state | active_output: %{output | stream_ref: :discarded}}, :capacity)

      _ ->
        skipped(%{state | active_output: %{output | stream_ref: :discarded}}, :unavailable)
    end
  end

  defp stream(%{active_output: %{stream_ref: ref}} = state, ms, final?) do
    case Map.get(state.clips, ref) do
      %{sealed?: false, bytes: bytes, grant: grant} = clip ->
        with true <- valid?(grant, state),
             {:ok, delta} <- Capture.progress(state, ms, bytes) do
          updated = seal(%{clip | bytes: bytes + byte_size(delta)}, final?)
          put_clip(state, ref, deliver(updated, delta))
        else
          _ -> fail(state, ref, :unavailable)
        end

      _ ->
        state
    end
  end

  defp deliver(%{job: nil} = clip, delta), do: %{clip | pcm: clip.pcm <> delta}

  defp deliver(clip, delta) do
    deadline = if clip.sealed?, do: ClipGrant.deadline(clip.grant)

    if deadline || delta != <<>>,
      do: ClipLifetime.append(clip.job, clip.grant.ref, delta, deadline)

    clip
  end

  defp seal(clip, false), do: clip

  defp seal(clip, true) do
    ClipGrant.seal(clip.grant, clip.bytes)
    Process.cancel_timer(clip.timer)
    %{clip | sealed?: true, timer: timer(clip.grant)}
  end

  defp timer(grant),
    do:
      Process.send_after(self(), {:vxpipe_sts_clip_timeout, grant.ref}, ClipGrant.deadline(grant),
        abs: true
      )

  defp register(state, grant, pcm, seal?) do
    clip =
      seal(
        %{
          grant: grant,
          pcm: pcm,
          bytes: byte_size(pcm),
          timer: timer(grant),
          job: nil,
          sealed?: false,
          permit: nil,
          monitor: nil,
          admission: nil
        },
        seal?
      )

    send(state.owner, {:vxpipe_sts_clip_request, self(), grant})
    put_clip(state, grant.ref, clip)
  end

  defp request(state, {:ok, _, ms} = receipt) do
    case Playout.played(state, receipt) do
      {:ok, pcm} when map_size(state.clips) < 2 ->
        grant = ClipGrant.new(state.active_output.capture.origin, ms)

        register(state, grant, pcm, false)

      {:ok, _pcm} ->
        skipped(state, :capacity)

      nil ->
        skipped(state, :not_requested)

      :unavailable ->
        skipped(state, :unavailable)
    end
  end

  defp skipped(%{active_output: output} = state, reason) do
    send(
      state.owner,
      {:vxpipe_sts_clip_skipped, self(), output.provider_turn, output.owner_sequence, reason}
    )

    state
  end

  def revoke(state) do
    Enum.each(state.clips, fn {_, clip} -> ClipPermit.revoke(clip.permit) end)
    ClipRecognition.revoke(state.agent_transcription)
    Enum.reduce(state.clips, state, fn {ref, _}, current -> fail(current, ref, :revoked) end)
  end

  def recheck(state) do
    Enum.reduce(state.clips, state, fn {ref, clip}, current ->
      if valid?(clip.grant, current), do: current, else: fail(current, ref, :revoked)
    end)
  end

  defp valid?(grant, state) do
    not state.held? and grant.origin.generation == state.output_generation and
      state.policy == state.input_policy.effective and ClipGrant.valid?(grant, state.input_policy)
  end

  defp fail(state, ref, reason) do
    send(state.owner, {:vxpipe_sts_clip_result, self(), ref, {:error, reason}})
    cancel(state, ref)
  end

  def start(
        %{owner: room} = state,
        ref,
        %ClipPermit{room: room, grant: %{ref: ref} = grant} = permit
      ) do
    case Map.get(state.clips, ref) do
      %{permit: nil, grant: ^grant} = clip ->
        with true <- valid?(grant, state),
             admission when is_pid(admission) <- GenServer.whereis(state.clip_admission) do
          monitor = monitor(admission, ref)
          ClipAdmission.reserve(admission, ref, ClipGrant.deadline(grant))
          put_clip(state, ref, %{clip | permit: permit, monitor: monitor, admission: admission})
        else
          false -> fail(state, ref, :revoked)
          _ -> fail(state, ref, :unavailable)
        end

      _ ->
        state
    end
  end

  def start(state, _, _), do: state

  # Only the queue that received this reservation can hand it back.
  # A late grant after cancellation must free its slot without receiving audio.
  def reserved(state, server, ref, {:ok, job}) when is_pid(job) do
    case Map.get(state.clips, ref) do
      %{admission: ^server, permit: permit, pcm: pcm, job: nil, monitor: monitor} = clip
      when is_binary(pcm) and not is_nil(permit) ->
        Process.demonitor(monitor, [:flush])
        admit(state, clip, job)

      %{job: ^job} ->
        state

      _ ->
        ClipLifetime.cancel(job, ref)
        state
    end
  end

  def reserved(state, server, ref, {:error, reason}) do
    case Map.get(state.clips, ref) do
      %{admission: ^server, job: nil, pcm: pcm} when is_binary(pcm) -> fail(state, ref, reason)
      _ -> state
    end
  end

  defp admit(state, %{grant: grant, pcm: pcm, permit: permit} = clip, job) do
    remaining = ClipGrant.deadline(grant) - System.monotonic_time(:millisecond)
    binding = %{state.agent_transcription | permit: permit}

    if valid?(grant, state) and ClipPermit.active?(permit) and
         ClipJob.allowed?(
           byte_size(pcm),
           binding.descriptor.format.sample_rate,
           min(remaining, 5_000)
         ) do
      monitor = monitor(job, grant.ref)
      ClipLifetime.submit(job, binding, pcm, grant.ref)
      if clip.sealed?, do: ClipLifetime.append(job, grant.ref, <<>>, ClipGrant.deadline(grant))
      put_clip(state, grant.ref, %{clip | job: job, pcm: nil, monitor: monitor})
    else
      ClipLifetime.cancel(job, grant.ref)
      fail(state, grant.ref, :revoked)
    end
  end

  defp monitor(pid, ref), do: :erlang.monitor(:process, pid, tag: {:vxpipe_sts_clip_down, ref})

  def down(state, ref, monitor, _pid) do
    case Map.get(state.clips, ref) do
      %{monitor: ^monitor} when is_reference(monitor) -> fail(state, ref, :unavailable)
      _ -> state
    end
  end

  def finish(state, job, result) when is_pid(job) do
    case Enum.find(state.clips, fn {_, clip} -> clip.job == job end) do
      {ref, clip} ->
        Process.demonitor(clip.monitor, [:flush])
        send(state.owner, {:vxpipe_sts_clip_result, self(), ref, result})
        # Keep the revocable grant until the room settles preceding clips.
        put_clip(state, ref, %{clip | job: nil, monitor: nil, sealed?: true})

      nil ->
        state
    end
  end

  def finish(state, _, _), do: state

  defp put_clip(state, ref, clip), do: %{state | clips: Map.put(state.clips, ref, clip)}

  def timeout(state, ref) do
    if Map.has_key?(state.clips, ref), do: fail(state, ref, :timeout), else: state
  end

  def cancel(state, ref) do
    case Map.pop(state.clips, ref) do
      {nil, _} ->
        state

      {clip, clips} ->
        Process.cancel_timer(clip.timer)
        ClipPermit.revoke(clip.permit)
        if clip.monitor, do: Process.demonitor(clip.monitor, [:flush])
        if clip.job, do: ClipLifetime.cancel(clip.job, ref)
        %{state | clips: clips}
    end
  end
end
