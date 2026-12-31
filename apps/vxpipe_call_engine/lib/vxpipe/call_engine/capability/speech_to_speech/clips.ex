defmodule Vxpipe.CallEngine.Capability.SpeechToSpeech.Clips do
  @moduledoc "Keeps short-lived PCM at the owning agent while authorizing its use with the room."
  alias Vxpipe.CallEngine.Capability.SpeechToSpeech.Playout
  alias Vxpipe.CallEngine.Speech.{ClipAdmission, ClipGrant, ClipJob, ClipLifetime, ClipPermit}

  def interrupted(%{agent_transcription: binding} = state, receipt, source)
      when not is_nil(binding) do
    offer(state, receipt, source)
  end

  def interrupted(state, _, _), do: state

  def offer(state, receipt), do: offer(state, receipt, :completed)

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

  defp request(state, {:ok, _, ms} = receipt) do
    case Playout.played(state, receipt) do
      {:ok, pcm} when map_size(state.clips) < 2 ->
        grant = ClipGrant.new(state.active_output.capture.origin, ms)

        timer =
          Process.send_after(self(), {:vxpipe_sts_clip_timeout, grant.ref}, grant.deadline,
            abs: true
          )

        clip = %{
          grant: grant,
          pcm: pcm,
          timer: timer,
          job: nil,
          permit: nil,
          monitor: nil,
          admission: nil
        }

        send(state.owner, {:vxpipe_sts_clip_request, self(), grant})
        %{state | clips: Map.put(state.clips, grant.ref, clip)}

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
          ClipAdmission.reserve(admission, ref, grant.deadline)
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
    remaining = grant.deadline - System.monotonic_time(:millisecond)
    binding = %{state.agent_transcription | permit: permit}

    if valid?(grant, state) and ClipPermit.active?(permit) and
         ClipJob.allowed?(byte_size(pcm), binding.descriptor.format.sample_rate, remaining) do
      monitor = monitor(job, grant.ref)
      ClipLifetime.submit(job, binding, pcm, grant.ref)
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
        put_clip(state, ref, %{clip | job: nil, monitor: nil})

      nil ->
        state
    end
  end

  def finish(state, _, _), do: state

  defp put_clip(state, ref, clip), do: %{state | clips: Map.put(state.clips, ref, clip)}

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
