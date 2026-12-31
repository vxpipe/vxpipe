defmodule Vxpipe.CallEngine.Capability.STSPlayoutTest do
  use ExUnit.Case, async: true
  @moduletag :capture_log

  alias Vxpipe.CallEngine.{ClipTestProvider, TestAudioOutputSink}
  alias Vxpipe.CallEngine.Capability.SpeechToSpeech.Playout
  alias Vxpipe.CallEngine.Media.{OutputSink, PlaybackDownsampler}
  alias Vxpipe.CallEngine.MediaPolicy.{Effective, Snapshot}
  alias Vxpipe.CallEngine.Speech.{Audio, ClipJob, ClipRecognition}
  alias Vxpipe.CallEngine.Provider.MorseCodeSTS.Session, as: STSSession

  setup do
    sink = start_supervised!({TestAudioOutputSink, observer: self()})
    options = [encoding: :linear16, sample_rate: 16_000]
    {:ok, stt} = ClipTestProvider.configure(options)

    {:ok, binding} =
      ClipRecognition.configure(
        ClipTestProvider.offer(),
        {ClipTestProvider, options},
        [observer: self()],
        stt.format
      )

    {:ok, descriptor} = STSSession.configure([])

    policy = %Effective{
      audio_routes: :unrestricted,
      transcript_routes: :unrestricted,
      save_transcripts: false,
      record_audio: false
    }

    snapshot = %Snapshot{
      effective: policy,
      revision: 3,
      present_participant_ids: MapSet.new(["caller", "agent"])
    }

    state = %{
      session: make_ref(),
      descriptor: %{descriptor | output_transcript?: false},
      room_format: %{sample_rate: 16_000, frame_samples: 320, channels: 1},
      output_generation: 9,
      held?: false,
      activation_id: make_ref(),
      agent_id: "agent",
      human_id: "caller",
      sink: sink,
      agent_transcription: binding,
      policy: policy,
      input_policy: snapshot,
      frame_identity: %{connection_id: "phone", command_id: "admit"},
      active_output: nil
    }

    output = %{
      input_samples: 0,
      filter: nil,
      output: %{ref: make_ref()},
      owner_sequence: 4,
      provider_turn: make_ref(),
      playback_done?: false,
      played_ms: 0,
      transcript_interval: 3
    }

    %{state: state, output: output}
  end

  test "a missing initial push cannot turn later speech into evidence for the start",
       %{output: output, state: state} do
    state = open(state, output)

    first = %Audio{
      session: state.session,
      request_ref: output.output.ref,
      producer: self(),
      sequence: 1,
      ref: make_ref(),
      payload: :binary.copy(<<0, 1>>, 320)
    }

    {_discarded, state} = Playout.frame(state.active_output, first, state)
    assert :unavailable = Playout.played(state, receipt(state, 20))

    state = push(state, :binary.copy(<<2, 3>>, 320))
    assert :ok = TestAudioOutputSink.playback_progress(state.sink, 20, 20)
    assert {:ok, _, 20} = played = Playout.interrupt(state.sink, state.active_output)
    assert :unavailable = Playout.played(state, played)
  end

  test "a missing intermediate push cannot substitute generated audio for a played suffix",
       %{output: output, state: state} do
    active = open(state, output) |> push(:binary.copy(<<0, 1>>, 320))

    middle = %Audio{
      session: state.session,
      request_ref: output.output.ref,
      producer: self(),
      sequence: 2,
      ref: make_ref(),
      payload: :binary.copy(<<2, 3>>, 320)
    }

    {_discarded, active} = Playout.frame(active.active_output, middle, active)
    active = push(active, :binary.copy(<<4, 5>>, 320))
    assert :ok = TestAudioOutputSink.playback_progress(active.sink, 40, 40)
    assert {:ok, _, 40} = played = Playout.interrupt(active.sink, active.active_output)
    assert :unavailable = Playout.played(active, played)
  end

  test "a queued completion cannot authorize a replacement listener even with the same handle",
       %{output: output, state: state} do
    active = open(state, output) |> push(:binary.copy(<<0, 1>>, 320))
    assert :ok = TestAudioOutputSink.playback_progress(active.sink, 20, 20)
    assert :ok = TestAudioOutputSink.playback_completed(active.sink)
    other = put_in(state, [:frame_identity, :connection_id], "other")
    other = open(other, output) |> push(:binary.copy(<<2, 3>>, 320))
    assert {:ok, 0} = OutputSink.interrupt(other.sink, other.active_output.sink_turn, self())
    assert :unknown = Playout.interrupt(other.sink, other.active_output)
    assert_receive {:vxpipe_audio_playback, _, _, {:completed, 20}}
  end

  test "interrupting a push awaiting credit counts only the confirmed packet",
       %{output: output, state: state} do
    state = open(state, output)
    pcm = :binary.copy(<<4, 5>>, 320)

    audio = %Audio{
      session: state.session,
      request_ref: output.output.ref,
      producer: self(),
      sequence: 1,
      ref: make_ref(),
      payload: pcm <> :binary.copy(<<6, 7>>, 320)
    }

    {frame, state} = Playout.frame(state.active_output, audio, state)
    assert :ok = GenServer.call(state.sink, {:block_output, true})
    {request, timer} = OutputSink.request_push(state.sink, frame)
    assert_receive {:test_audio_output, _, ^frame}, 1_000
    assert :ok = TestAudioOutputSink.playback_progress(state.sink, 20, 40)
    assert {:ok, _, 20} = played = Playout.interrupt(state.sink, state.active_output)
    assert {:reply, {:error, :interrupted}} = :gen_server.receive_response(request, 1_000)
    Process.cancel_timer(timer)
    assert {:ok, ^pcm} = Playout.played(state, played)
  end

  test "a new listener on the same sink cannot reuse the previous capture's receipt",
       %{output: output, state: state} do
    active = open(state, output) |> push(:binary.copy(<<0, 1>>, 320))
    assert :ok = TestAudioOutputSink.playback_progress(active.sink, 20, 20)
    assert {:ok, _, 20} = played = Playout.interrupt(active.sink, active.active_output)
    replacement = put_in(state, [:frame_identity, :connection_id], "replacement")
    pcm = :binary.copy(<<2, 3>>, 320)
    replacement = open(replacement, output) |> push(pcm)
    assert {:ok, ^pcm} = Playout.played(replacement, receipt(replacement, 20))
    assert :unavailable = Playout.played(replacement, played)
  end

  test "rechecking on hold drops a clip even if the same listener later resumes",
       %{output: output, state: state} do
    active = open(state, output) |> push(:binary.copy(<<0, 1>>, 320))
    held = Playout.recheck(%{active | held?: true})
    resumed = Playout.recheck(%{held | held?: false})
    assert :unavailable = Playout.played(resumed, receipt(active, 20))
  end

  test "a clear before the first full packet makes even the next completed packet unusable",
       %{output: output, state: state} do
    state = open(state, output) |> push(<<0, 1>>)
    assert {:ok, 0} = OutputSink.clear(state.sink)
    state = push(state, :binary.copy(<<2, 3>>, 320))
    assert :ok = TestAudioOutputSink.playback_progress(state.sink, 20, 20)
    assert {:ok, _, 20} = played = Playout.interrupt(state.sink, state.active_output)
    assert :unavailable = Playout.played(state, played)
  end

  test "a suffix played on a new sink clock cannot authorize an earlier unplayed prefix",
       %{output: output, state: state} do
    active = open(state, output) |> push(:binary.copy(<<0, 1>>, 320))
    assert {:ok, 0} = OutputSink.clear(active.sink)
    active = push(active, :binary.copy(<<2, 3>>, 320))
    assert :ok = TestAudioOutputSink.playback_progress(active.sink, 20, 20)
    assert {:ok, _, 20} = played = Playout.interrupt(active.sink, active.active_output)
    assert :unavailable = Playout.played(active, played)
  end

  test "cutting ten seconds at two seconds submits exactly the authorized, locally played samples",
       %{output: output, state: state} do
    jobs = start_supervised!(ClipJob.supervisor_spec())
    pcm = for i <- 1..160_000, into: <<>>, do: <<i::little-16>>
    state = open(state, output)

    state =
      Enum.reduce(for(<<chunk::binary-size(6_400) <- pcm>>, do: chunk), state, &push(&2, &1))

    refute_received {:allocated, _, _}
    assert :ok = TestAudioOutputSink.playback_progress(state.sink, 2_000, 10_000)
    assert :unavailable = Playout.played(state, :unknown)
    assert {:ok, _, 2_000} = receipt = Playout.interrupt(state.sink, state.active_output)
    assert {:ok, clip} = Playout.played(state, receipt)
    assert {:ok, job} = ClipJob.start(jobs, state.agent_transcription, clip, now() + 4_000)
    monitor = Process.monitor(job)
    assert_receive {:allocated, provider, _}, 1_000
    submitted = accepted_audio(provider, <<>>)
    assert byte_size(submitted) == 64_000
    assert submitted == binary_part(pcm, 0, 64_000)
    assert_receive {:vxpipe_clip, ^job, {:ok, "heard"}}, 1_000
    assert_receive {:DOWN, ^monitor, :process, ^job, _}, 1_000
  end

  test "holding, revoking, rotating or losing the receipt cannot lend the old prefix",
       %{output: output, state: state} do
    state = open(state, output) |> push(:binary.copy(<<0, 1>>, 640))
    assert :unavailable = Playout.played(state, :unknown)
    assert :silent = Playout.played(state, receipt(state, 0))
    assert {:ok, heard} = Playout.played(state, receipt(state, 20))
    assert byte_size(heard) == 640

    for changed <- [
          %{state | held?: true},
          %{state | agent_id: "other"},
          %{state | human_id: "staff"},
          %{state | activation_id: make_ref()},
          %{state | output_generation: 10},
          %{state | sink: self()},
          put_in(state.frame_identity.connection_id, "phone-2"),
          put_in(state.frame_identity.command_id, "new"),
          put_in(state.active_output.owner_sequence, 5),
          put_in(state.active_output.sink_turn, "other"),
          put_in(state.active_output.output.ref, make_ref()),
          put_in(state.active_output.provider_turn, make_ref()),
          put_in(state.input_policy.revision, 4)
        ] do
      assert :unavailable = Playout.played(changed, receipt(state, 20))
    end

    denied = %{state.policy | transcript_routes: %{}}
    revoked = %{state | policy: denied, input_policy: %{state.input_policy | effective: denied}}
    assert :unavailable = Playout.played(revoked, receipt(state, 20))
    new = Playout.recheck(revoked)

    assert :unavailable =
             Playout.played(
               %{new | policy: state.policy, input_policy: state.input_policy},
               receipt(state, 20)
             )
  end

  test "a valid receipt for a different listener cannot release this listener's longer clip", %{
    state: state,
    output: output
  } do
    pcm = :binary.copy(<<0, 5>>, 960)
    first = open(state, output) |> push(pcm)
    assert :ok = TestAudioOutputSink.playback_progress(first.sink, 60, 60)
    receipt = Playout.interrupt(first.sink, first.active_output)
    assert {:ok, ^pcm} = Playout.played(first, receipt)
    assert :unavailable = Playout.played(first, {:ok, 60})

    other =
      start_supervised!(
        Supervisor.child_spec({TestAudioOutputSink, observer: self()}, id: :second)
      )

    second = open(%{state | sink: other, human_id: "caller"}, output) |> push(pcm)
    assert :unavailable = Playout.played(second, receipt)
    assert :ok = TestAudioOutputSink.playback_progress(other, 20, 60)
    own = Playout.interrupt(other, second.active_output)
    assert {:ok, cut} = Playout.played(second, own)
    assert byte_size(cut) == 640

    later = open(state, %{output | output: %{ref: make_ref()}}) |> push(pcm)
    assert :unavailable = Playout.played(later, receipt)
  end

  test "allocation uses the listener connection and leaves the room's command with the authority",
       %{output: output, state: state} do
    identity = %{
      tenant_id: "tenant",
      room_id: "room",
      incarnation_id: "incarnation",
      participant_id: "caller",
      connection_id: "phone"
    }

    active = open(%{state | frame_identity: identity}, output) |> push(<<0, 1, 2, 3>>)
    assert {:ok, <<0, 1, 2, 3>>} = Playout.played(active, receipt(active, 20))

    other = put_in(active.frame_identity.participant_id, "other")
    assert :unavailable = Playout.played(other, receipt(active, 20))
  end

  test "a stalled output releases its retained PCM and cannot expire the replacement",
       %{output: output, state: state} do
    active = open(state, output) |> push(<<0, 1, 2, 3>>)
    assert %Vxpipe.CallEngine.Speech.PlayedAudio{} = active.active_output.capture
    assert is_reference(active.active_output.capture_timer)
    assert ^active = Playout.expire(active, make_ref())
    expired = Playout.expire(active, active.active_output.sink_turn)
    assert :unavailable = expired.active_output.capture
    assert :unavailable = Playout.played(expired, receipt(active, 20))
    assert false == Process.read_timer(active.active_output.capture_timer)
    next = open(state, output)
    assert ^next = Playout.expire(next, active.active_output.sink_turn)
    assert :ok = Playout.retire(next)
    assert false == Process.read_timer(next.active_output.capture_timer)
  end

  test "native models and absent demand leave no buffer", %{output: output, state: state} do
    policy = %{state.policy | transcript_routes: %{}}

    for bypass <- [
          put_in(state.descriptor.output_transcript?, true),
          %{state | agent_transcription: nil},
          %{state | policy: policy, input_policy: %{state.input_policy | effective: policy}}
        ] do
      state = open(bypass, output) |> push(<<0, 1, 2, 3>>)
      refute Map.has_key?(state.active_output, :capture)
      assert nil == Playout.played(state, receipt(state, 20))
    end
  end

  test "the 24 kHz tail is eligible only when flushed to the output", %{
    output: output,
    state: state
  } do
    state = put_in(state.descriptor.format.sample_rate, 24_000)
    input = :binary.copy(<<1, 4>>, 1_440)
    {pcm, 0, filter} = PlaybackDownsampler.push(PlaybackDownsampler.new(), input)
    {tail, _} = PlaybackDownsampler.finish(filter)
    assert byte_size(tail) > 0
    state = open(state, output) |> push(input)
    assert {:ok, ^pcm} = Playout.played(state, receipt(state, 60))
    {frame, state} = Playout.tail(state)
    assert frame.payload == tail
    assert :ok = OutputSink.push(state.sink, frame)
    assert {:ok, heard} = Playout.played(state, receipt(state, 60))
    assert heard == pcm <> tail
    assert byte_size(heard) == 1_920
  end

  defp receipt(state, ms), do: Playout.receipt(state.sink, state.active_output, ms)

  defp open(state, output), do: %{state | active_output: Playout.open(output, state)}

  defp push(state, pcm) do
    output = state.active_output

    audio = %Audio{
      session: state.session,
      request_ref: output.output.ref,
      producer: self(),
      sequence: 1,
      ref: make_ref(),
      payload: pcm
    }

    {frame, state} = Playout.frame(output, audio, state)
    assert :ok = OutputSink.push(state.sink, frame)
    assert_receive {:test_audio_output, _, ^frame}
    state
  end

  defp accepted_audio(provider, acc) do
    assert_receive {:clip_command, ^provider, command, from}, 1_000

    case command do
      {:audio, chunk} ->
        GenServer.reply(from, :ok)
        accepted_audio(provider, acc <> chunk)

      :finish ->
        fields = [turn_ref: make_ref(), text: "heard", endpointing: :provider_gap]
        assert :ok = GenServer.call(provider, {:emit, :turn_ended, fields})
        assert :ok = GenServer.call(provider, {:emit, :input_finished, []})
        GenServer.reply(from, :ok)
        acc
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
