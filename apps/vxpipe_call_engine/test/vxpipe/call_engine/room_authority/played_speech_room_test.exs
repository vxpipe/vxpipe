defmodule Vxpipe.CallEngine.RoomAuthority.PlayedSpeechRoomTest do
  use ExUnit.Case, async: false
  @moduletag :capture_log

  alias Vxpipe.CallEngine.TestPlayedSpeechRoom, as: PlayedRoom
  alias Vxpipe.CallEngine.Capability.SpeechToSpeech.Tree
  alias Vxpipe.CallEngine
  alias Vxpipe.CallEngine.TestAudioOutputSink
  alias Vxpipe.CallEngine.Event.AgentSpeechStarted
  alias Vxpipe.CallEngine.Event.AgentTurnCompleted
  alias Vxpipe.CallEngine.Event.TextOutput

  test "a room becomes ready with its bounded agent supervisor and no idle transcription session" do
    ctx = PlayedRoom.room()
    assert is_pid(ctx.capability)
    jobs = Tree.clip_jobs(ctx.capability)
    assert is_pid(jobs)
    assert %{active: 0} = DynamicSupervisor.count_children(jobs)
    refute_received {:allocated, _, _}
  end

  test "an agent without native text releases playback and starts only the played clip" do
    ctx = PlayedRoom.room()
    {turn, output} = PlayedRoom.speak(ctx)
    assert_receive {:vxpipe_speech_output_settled, _, ^turn, ^output, 20}
    assert_receive {:allocated, provider, _}, 1_000
    assert_receive {:clip_command, ^provider, {:audio, pcm}, _}, 1_000
    assert byte_size(pcm) == 640
    assert is_nil(:sys.get_state(ctx.capability).active_output)
  end

  test "a retired turn receives the recognized words once under its original command" do
    ctx = PlayedRoom.room()
    PlayedRoom.speak(ctx)
    assert_receive {:vxpipe_event, %AgentSpeechStarted{} = started}, 1_000
    assert_receive {:vxpipe_event, %AgentTurnCompleted{}}, 1_000
    assert :sys.get_state(ctx.authority).sts_turns == %{}
    assert_receive {:allocated, provider, _}, 1_000
    refute_received {:vxpipe_event, %TextOutput{}}
    PlayedRoom.complete(provider, "The agent, heard.")
    assert_receive {:vxpipe_event, %TextOutput{text: "The agent, heard."} = text}, 1_000
    assert text.command_id == started.command_id
    assert text.correlation_id == started.correlation_id
    assert text.connection_id == started.connection_id
    assert text.participant_id == ctx.agent.participant_id
    assert :sys.get_state(ctx.authority).agent_clips == []
    refute_received {:vxpipe_event, %TextOutput{}}
  end

  test "out of order jobs release the second result only after the first result" do
    ctx = PlayedRoom.room()
    PlayedRoom.speak(ctx)
    assert_receive {:allocated, first, _}, 1_000
    PlayedRoom.speak(ctx, 1)
    assert_receive {:allocated, second, _}, 1_000
    PlayedRoom.complete(second, "Two.")
    refute_received {:vxpipe_event, %TextOutput{}}
    PlayedRoom.complete(first, "One.")
    assert_receive {:vxpipe_event, %TextOutput{text: first_text}}, 1_000
    assert first_text == "One."
    assert_receive {:vxpipe_event, %TextOutput{text: "Two."}}, 1_000
    refute_received {:vxpipe_event, %TextOutput{}}
  end

  test "an interruption recognizes the confirmed prefix without waiting for native words" do
    ctx = PlayedRoom.room()
    audio = :binary.copy(<<1_800::little-16>>, 480) <> :binary.copy(<<12_000::little-16>>, 480)
    {_, _, frame} = PlayedRoom.start_speech_frame(ctx, 0, audio)
    <<heard::binary-size(640), rest::binary>> = frame.payload
    assert byte_size(rest) > 0
    refute binary_part(heard, 0, byte_size(rest)) == rest
    assert_receive {:vxpipe_event, %AgentSpeechStarted{} = started}, 1_000
    assert :ok = TestAudioOutputSink.playback_progress(ctx.sink, 20, 40)
    assert {:ok, 20} = CallEngine.Capability.SpeechToSpeech.interrupt(ctx.capability)
    assert_receive {:vxpipe_event, %CallEngine.Event.AgentTurnInterrupted{played_ms: 20}}, 1_000
    assert_receive {:allocated, provider, _}, 1_000
    assert_receive {:clip_command, ^provider, {:audio, pcm}, _} = push, 1_000
    assert pcm == heard
    send(self(), push)
    PlayedRoom.complete(provider, "Heard part.")
    assert_receive {:vxpipe_event, %TextOutput{text: "Heard part."} = text}, 1_000
    assert text.command_id == started.command_id
    refute_received {:vxpipe_event, %TextOutput{}}
  end

  test "an unknown receipt marks a gap without submitting even a single sample" do
    ctx = PlayedRoom.room()
    PlayedRoom.start_speech(ctx, 0, 960)
    assert_receive {:vxpipe_event, %AgentSpeechStarted{} = started}, 1_000
    assert {:ok, _} = CallEngine.Media.OutputSink.clear(ctx.sink)
    assert {:ok, 0} = CallEngine.Capability.SpeechToSpeech.interrupt(ctx.capability)
    assert_receive {:vxpipe_event, %CallEngine.Event.AgentTurnInterrupted{played_ms: 0}}, 1_000
    assert_receive {:test_archive_fact, %{kind: :agent_transcript_unavailable} = gap}, 1_000
    assert gap.command_id == started.command_id
    assert gap.correlation_id == started.correlation_id
    assert gap.payload == %{"reason" => "unknown_playback"}
    refute_received {:allocated, _, _}
    refute_received {:vxpipe_event, %TextOutput{}}
  end

  test "confirmed silence settles without a transcript gap or a recognition job" do
    ctx = PlayedRoom.room()
    PlayedRoom.start_speech(ctx, 0, 960)
    assert {:ok, 0} = CallEngine.Capability.SpeechToSpeech.interrupt(ctx.capability)
    assert_receive {:vxpipe_event, %CallEngine.Event.AgentTurnInterrupted{played_ms: 0}}, 1_000
    assert_receive {:test_archive_fact, %{kind: :agent_turn_interrupted}}, 1_000
    assert :sys.get_state(ctx.authority).agent_clips == []
    refute_received {:test_archive_fact, %{kind: :agent_transcript_unavailable}}
    refute_received {:allocated, _, _}
    refute_received {:vxpipe_event, %TextOutput{}}
  end

  test "a hold before the first played sample has no gap or job" do
    ctx = PlayedRoom.room()
    {turn, _} = PlayedRoom.start_speech(ctx, 0, 960)
    assert :ok = CallEngine.Capability.SpeechToSpeech.hold(ctx.capability)
    assert_receive {:vxpipe_speech_output_drain, ^turn}, 1_000
    assert_receive {:test_archive_fact, %{kind: :agent_turn_interrupted}}, 1_000
    refute_received {:test_archive_fact, %{kind: :agent_transcript_unavailable}}
    refute_received {:allocated, _, _}
  end

  test "a hold after partial playback records one gap without submitting the revoked prefix" do
    ctx = PlayedRoom.room()
    {turn, _} = PlayedRoom.start_speech(ctx, 0, 960)
    assert :ok = TestAudioOutputSink.playback_progress(ctx.sink, 20, 40)
    assert :ok = CallEngine.Capability.SpeechToSpeech.hold(ctx.capability)
    assert_receive {:vxpipe_speech_output_drain, ^turn}, 1_000

    assert_receive {:test_archive_fact,
                    %{kind: :agent_transcript_unavailable, payload: %{"reason" => "revoked"}}},
                   1_000

    assert_receive {:test_archive_fact, %{kind: :agent_turn_interrupted}}, 1_000
    refute_received {:test_archive_fact, %{kind: :agent_transcript_unavailable}}
    refute_received {:allocated, _, _}
  end

  for interruption <- [:hold, :unknown_playback] do
    test "#{interruption} avoids a gap when no transcript was requested" do
      ctx = PlayedRoom.room(:provider, %{save_transcripts: false, transcript_routes: %{}})
      PlayedRoom.start_speech(ctx, 0, 960)
      stop_output(ctx, unquote(interruption))
      assert_receive {:test_archive_fact, %{kind: :agent_turn_interrupted}}, 1_000
      refute_received {:test_archive_fact, %{kind: :agent_transcript_unavailable}}
      refute_received {:allocated, _, _}
    end
  end

  defp stop_output(ctx, :hold) do
    assert :ok = TestAudioOutputSink.playback_progress(ctx.sink, 20, 40)
    assert :ok = CallEngine.Capability.SpeechToSpeech.hold(ctx.capability)
  end

  defp stop_output(ctx, :unknown_playback) do
    assert {:ok, _} = CallEngine.Media.OutputSink.clear(ctx.sink)
    assert {:ok, 0} = CallEngine.Capability.SpeechToSpeech.interrupt(ctx.capability)
  end

  test "an expired head yields one gap before the next recognized words" do
    ctx = PlayedRoom.room()
    PlayedRoom.speak(ctx)
    assert_receive {:allocated, first, _}, 1_000
    first_monitor = Process.monitor(first)
    PlayedRoom.speak(ctx, 1)
    assert_receive {:allocated, second, _}, 1_000
    PlayedRoom.complete(second, "Next.")
    [pending | _] = :sys.get_state(ctx.authority).agent_clips
    send(ctx.authority, {:vxpipe_sts_clip_expired, pending.grant.ref})
    assert_receive {:test_archive_fact, %{kind: :agent_transcript_unavailable} = gap}, 1_000
    assert gap.command_id == pending.turn.command_id
    assert gap.payload == %{"reason" => "timeout"}
    assert_receive {:DOWN, ^first_monitor, :process, ^first, _}, 1_000
    assert_receive {:vxpipe_event, %TextOutput{text: "Next."}}, 1_000

    send(
      ctx.authority,
      {:vxpipe_sts_clip_result, ctx.capability, pending.grant.ref, {:ok, "Late"}}
    )

    assert :sys.get_state(ctx.authority).agent_clips == []
    refute_received {:test_archive_fact, %{kind: :agent_transcript_unavailable}}
    refute_received {:vxpipe_event, %TextOutput{}}
  end

  test "a third clip records bounded overload without launching another task" do
    ctx = PlayedRoom.room()
    PlayedRoom.speak(ctx)
    assert_receive {:allocated, first, _}, 1_000
    PlayedRoom.speak(ctx, 1)
    assert_receive {:allocated, second, _}, 1_000
    PlayedRoom.speak(ctx, 2)
    assert_receive {:vxpipe_event, %AgentTurnCompleted{}}, 1_000
    assert_receive {:vxpipe_event, %AgentTurnCompleted{}}, 1_000
    assert_receive {:vxpipe_event, %AgentTurnCompleted{}}, 1_000
    _ = :sys.get_state(ctx.authority)
    refute_received {:test_archive_fact, %{kind: :agent_transcript_unavailable}}
    assert length(:sys.get_state(ctx.authority).agent_clips) == 2
    refute_received {:allocated, _, _}
    PlayedRoom.complete(first, "First")
    PlayedRoom.complete(second, "Second")
    assert_receive {:vxpipe_event, %TextOutput{text: "First"}}, 1_000
    assert_receive {:vxpipe_event, %TextOutput{text: "Second"}}, 1_000
    assert_receive {:test_archive_fact, %{kind: :agent_transcript_unavailable} = gap}, 1_000
    assert gap.payload == %{"reason" => "capacity"}

    assert_receive {:test_archive_fact,
                    %{kind: :agent_output_generated, payload: %{"text" => "Second"}} = event},
                   1_000

    assert gap.sequence > event.sequence
    refute_received {:vxpipe_event, %TextOutput{}}
  end

  test "an agent cannot substitute a native transcript during selected recognition" do
    ctx = PlayedRoom.room()
    {turn, _} = PlayedRoom.start_speech(ctx, 0, 480)
    assert_receive {:vxpipe_event, %AgentSpeechStarted{}}, 1_000
    state = :sys.get_state(ctx.authority)
    seq = Map.fetch!(state.sts_turns, turn).source_sequence
    snapshot = CallEngine.MediaPolicy.Authority.snapshot(state.media_policy_authority)
    participant = ctx.agent.participant_id
    interval = CallEngine.MediaPolicy.Snapshot.interval(snapshot, :speech_to_text, participant)

    send(
      ctx.authority,
      {:vxpipe_sts_agent_transcript, ctx.capability, participant, "Wrong.", turn, 20, interval,
       seq}
    )

    assert Map.fetch!(:sys.get_state(ctx.authority).sts_turns, turn).text_published? == false
    refute_received {:vxpipe_event, %TextOutput{}}
  end

  test "an exited job retires the recognizer and records a gap immediately" do
    ctx = PlayedRoom.room()
    PlayedRoom.speak(ctx)
    assert_receive {:allocated, provider, _}, 1_000
    monitor = Process.monitor(provider)
    [clip] = Map.values(:sys.get_state(ctx.capability).clips)
    Process.exit(clip.job, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^provider, _}, 1_000
    assert_receive {:test_archive_fact, %{kind: :agent_transcript_unavailable}}, 1_000
    assert :sys.get_state(ctx.authority).agent_clips == []
    refute_received {:vxpipe_event, %TextOutput{}}
  end

  test "room allocations preserve the ordered provider history handoff" do
    ctx = PlayedRoom.room()
    assert :sys.get_state(ctx.capability).room_history_barrier?
  end

  test "a reseed sees already played words before its room acknowledgement" do
    %{capability: capability, authority: authority} = ctx = PlayedRoom.room()
    PlayedRoom.speak(ctx)
    assert_receive {:allocated, provider, _}, 1_000
    ref = make_ref()
    :erlang.trace(capability, true, [:receive])
    send(authority, {:vxpipe_sts_reseed_room_barrier, capability, ref})
    _ = :sys.get_state(authority)
    PlayedRoom.complete(provider, "Goodbye.")

    assert_receive {:trace, ^capability, :receive, {event, ^authority, data}}
                   when event in [:vxpipe_sts_published_history, :vxpipe_sts_reseed_room_ready],
                   1_000

    assert {event, data} == {:vxpipe_sts_published_history, {:agent, "Goodbye."}}

    assert_receive {:trace, ^capability, :receive,
                    {:vxpipe_sts_reseed_room_ready, ^authority, ^ref}},
                   1_000
  end

  test "a provider reply with no permitted transcript consumer does not start recognition" do
    ctx = PlayedRoom.room(:provider, %{save_transcripts: false, transcript_routes: %{}})
    PlayedRoom.speak(ctx)
    assert_receive {:vxpipe_event, %AgentTurnCompleted{}}, 1_000
    assert :sys.get_state(ctx.authority).agent_clips == []
    assert :sys.get_state(ctx.capability).clips == %{}
    refute_received {:allocated, _, _}
    refute_received {:vxpipe_event, %TextOutput{}}

    refute_received {:test_archive_fact,
                     %{kind: :usage_observed, payload: %{"capability" => "speech_to_text"}}}
  end

  test "a queue lost during startup is replaced before the room accepts speech" do
    ctx =
      PlayedRoom.room(:provider, %{}, fn capability, accept ->
        restart_child(capability, :clip_admission)
        accept.()
      end)

    state = :sys.get_state(ctx.capability)
    assert state.readiness == :ready
    refute inspect(state.agent_transcription) =~ "test-transcription"
    refute inspect(:sys.get_status(ctx.capability)) =~ "test-transcription"
    refute_received {:allocated, _, _}
  end

  test "a lost worker supervisor is replaced without restarting the current speech session" do
    ctx = PlayedRoom.room()
    jobs = restart_child(ctx.capability, :clip_jobs)
    assert Tree.clip_jobs(ctx.capability) == jobs
    assert %{active: 0} = DynamicSupervisor.count_children(jobs)
    assert :sys.get_state(ctx.capability).readiness == :ready
    refute_received {:allocated, _, _}
  end

  for key <- [:clip_jobs, :clip_admission] do
    test "provider acceptance during a #{key} restart waits for the replacement" do
      ctx =
        PlayedRoom.room(:provider, %{}, fn capability, accept ->
          scope = Tree.clip_supervisor(capability)
          name = Map.fetch!(:sys.get_state(capability), unquote(key))
          pid = GenServer.whereis(name)
          monitor = Process.monitor(pid)
          :ok = :sys.suspend(scope)
          :erlang.trace(capability, true, [:receive])

          try do
            Process.exit(pid, :kill)
            assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}, 1_000
            assert is_nil(GenServer.whereis(name))
            accept.()

            assert_receive {:trace, ^capability, :receive, {:vxpipe_speech, %{kind: :ready}}},
                           1_000

            assert :sys.get_state(capability).readiness == :preparing
            refute_received {:vxpipe_call_ready, _}
          after
            :ok = :sys.resume(scope)
          end

          :erlang.trace(capability, false, [:receive])
        end)

      assert :sys.get_state(ctx.capability).readiness == :ready
      refute_received {:allocated, _, _}
    end
  end

  test "an exhausted recognition supervisor cannot leave the speech session ready" do
    ctx = PlayedRoom.room()
    supervisor = Tree.clip_supervisor(ctx.capability)
    down = Process.monitor(supervisor)
    session = Process.monitor(ctx.capability)
    for _ <- 1..3, do: restart_child(ctx.capability, :clip_admission)
    child = GenServer.whereis(:sys.get_state(ctx.capability).clip_admission)
    Process.exit(child, :kill)
    assert_receive {:DOWN, ^down, :process, ^supervisor, _}, 1_000
    assert_receive {:DOWN, ^session, :process, _, _}, 1_000
  end

  defp restart_child(capability, key) do
    name = Map.fetch!(:sys.get_state(capability), key)
    child = GenServer.whereis(name)
    supervisor = Tree.clip_supervisor(capability)
    :erlang.trace(supervisor, true, [:receive])
    monitor = Process.monitor(child)
    Process.exit(child, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^child, :killed}, 1_000
    assert_receive {:trace, ^supervisor, :receive, {:EXIT, ^child, :killed}}, 1_000
    _ = Supervisor.which_children(supervisor)
    :erlang.trace(supervisor, false, [:receive])
    fresh = GenServer.whereis(name)
    assert is_pid(fresh)
    assert fresh != child
    fresh
  end
end
