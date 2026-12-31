defmodule Vxpipe.CallEngine.RoomAuthority.PlayedSpeechLifetimeTest do
  use ExUnit.Case, async: false
  @moduletag :capture_log

  alias Vxpipe.CallEngine.TestPlayedSpeechRoom, as: PlayedRoom
  alias Vxpipe.CallEngine
  alias Vxpipe.CallEngine.TestAudioOutputSink
  alias Vxpipe.CallEngine.Event.AgentSpeechStarted
  alias Vxpipe.CallEngine.Event.AgentTurnCompleted
  alias Vxpipe.CallEngine.Event.TextOutput

  test "a retired output loses its grant between playback and room admission" do
    %{authority: room, capability: capability} = ctx = PlayedRoom.room()
    {turn, output} = PlayedRoom.start_speech(ctx, 0, 480)
    assert_receive {:vxpipe_event, %AgentSpeechStarted{} = started}, 1_000

    assert :ok =
             GenServer.call(
               ctx.provider,
               {:emit, :output_completed, [turn_ref: turn, request_ref: output]}
             )

    assert_receive {:test_audio_output_finish, _, _}, 1_000
    assert :ok = TestAudioOutputSink.playback_progress(ctx.sink, 20, 20)
    authority = :sys.get_state(room).media_policy_authority
    :erlang.trace(capability, true, [:send])
    :ok = :sys.suspend(room)

    try do
      assert :ok = TestAudioOutputSink.playback_completed(ctx.sink)

      assert_receive {:trace, ^capability, :send, {:vxpipe_sts_clip_request, ^capability, grant},
                      ^room},
                     1_000

      # A delayed permission from a different output cannot authorize this one.
      stale = CallEngine.Speech.ClipPermit.new(%{grant | ref: make_ref()}, authority)
      send(capability, {:vxpipe_sts_clip_granted, room, grant.ref, %{stale | room: room}})
      assert is_nil(Map.fetch!(:sys.get_state(capability).clips, grant.ref).permit)

      assert {:ok, _} =
               CallEngine.MediaPolicy.Authority.leave(authority, ctx.command.participant_id)
    after
      :ok = :sys.resume(room)
    end

    assert_receive {:test_archive_fact,
                    %{kind: :agent_transcript_unavailable, payload: %{"reason" => "revoked"}} =
                      gap},
                   1_000

    assert gap.command_id == started.command_id
    assert :sys.get_state(room).agent_clips == []
    refute_received {:allocated, _, _}
    refute_received {:vxpipe_event, %TextOutput{}}
  end

  test "a blocked final permission check does not strand a completed clip in the room" do
    ctx = PlayedRoom.room()
    PlayedRoom.speak(ctx)
    assert_receive {:allocated, provider, _}, 1_000
    assert_receive {:clip_command, ^provider, {:audio, _}, accepted}, 1_000
    GenServer.reply(accepted, :ok)
    assert_receive {:clip_command, ^provider, :finish, final}, 1_000
    state = :sys.get_state(ctx.authority)
    :ok = :sys.suspend(state.media_policy_authority)

    try do
      PlayedRoom.finish_clip(provider, final, "Cannot verify.")
      assert_receive {:test_archive_fact, %{kind: :agent_transcript_unavailable}}, 600
      assert :sys.get_state(ctx.authority, 500).agent_clips == []
    after
      :ok = :sys.resume(state.media_policy_authority)
    end

    refute_received {:vxpipe_event, %TextOutput{}}
  end

  test "a queued recognition result cannot win a race against its absolute deadline" do
    ctx = PlayedRoom.room()
    PlayedRoom.speak(ctx)
    assert_receive {:allocated, provider, _}, 1_000
    assert_receive {:clip_command, ^provider, {:audio, _}, accepted}, 1_000
    GenServer.reply(accepted, :ok)
    assert_receive {:clip_command, ^provider, :finish, final}, 1_000

    :sys.replace_state(ctx.authority, fn room ->
      [entry] = room.agent_clips
      expired = put_in(entry.grant.deadline, System.monotonic_time(:millisecond) - 1)
      %{room | agent_clips: [expired]}
    end)

    PlayedRoom.finish_clip(provider, final, "Too late.")
    assert_receive {:test_archive_fact, %{kind: :agent_transcript_unavailable}}, 1_000
    assert :sys.get_state(ctx.authority).agent_clips == []
    refute_received {:vxpipe_event, %TextOutput{}}
  end

  test "a stalled admission supervisor cannot hold playback credit or prevent cancellation" do
    %{capability: capability} = ctx = PlayedRoom.room()
    admission = GenServer.whereis(:sys.get_state(capability).clip_admission)
    :erlang.trace(capability, true, [:receive])
    :ok = :sys.suspend(admission)

    try do
      PlayedRoom.speak(ctx)
      assert_receive {:trace, ^capability, :receive, {:vxpipe_sts_clip_granted, _, _, _}}, 1_000
      assert %{active_output: nil} = :sys.get_state(capability, 500)
      assert :ok = CallEngine.Capability.SpeechToSpeech.hold(capability)
      assert_receive {:test_archive_fact, %{kind: :agent_transcript_unavailable}}, 1_000
    after
      :ok = :sys.resume(admission)
    end

    assert_receive {:trace, ^capability, :receive,
                    {:vxpipe_sts_clip_reserved, ^admission, _, {:ok, job}}},
                   1_000

    monitor = Process.monitor(job)
    assert_receive {:DOWN, ^monitor, :process, ^job, _}, 1_000
    assert :sys.get_state(capability).clips == %{}
    refute_received {:allocated, _, _}
  end

  for scope <- [:clip_admission, :clip_jobs] do
    test "loss of #{scope} abandons only the pending clip and the next output succeeds" do
      ctx = PlayedRoom.room()
      cap = ctx.capability
      name = Map.fetch!(:sys.get_state(cap), unquote(scope))
      gone = GenServer.whereis(name)
      monitor = Process.monitor(gone)
      supervisor = CallEngine.Capability.SpeechToSpeech.Tree.clip_supervisor(cap)
      :erlang.trace(supervisor, true, [:receive])
      block_clip(ctx, unquote(scope), gone)
      Process.exit(gone, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^gone, :killed}, 1_000
      assert_receive {:trace, ^supervisor, :receive, {:EXIT, ^gone, :killed}}, 1_000
      _ = Supervisor.which_children(supervisor)
      assert_receive {:test_archive_fact, %{kind: :agent_transcript_unavailable}}, 1_000
      assert_receive {:vxpipe_event, %AgentTurnCompleted{}}, 1_000
      assert :sys.get_state(cap).clips == %{}
      refute_received {:allocated, _, _}
      refute_received {:vxpipe_event, %TextOutput{}}
      PlayedRoom.speak(ctx, 1)
      assert_receive {:allocated, provider, _}, 1_000
      PlayedRoom.complete(provider, "Still speaking.")
      assert_receive {:vxpipe_event, %TextOutput{text: "Still speaking."}}, 1_000
    end
  end

  defp block_clip(%{capability: cap} = ctx, :clip_admission, queue) do
    :ok = :sys.suspend(queue)
    :erlang.trace(cap, true, [:receive])
    PlayedRoom.speak(ctx)
    assert_receive {:trace, ^cap, :receive, {:vxpipe_sts_clip_granted, _, _, _}}, 1_000
    _ = :sys.get_state(cap)
    :erlang.trace(cap, false, [:receive])
  end

  defp block_clip(ctx, :clip_jobs, _) do
    PlayedRoom.speak(ctx)
    assert_receive {:allocated, provider, _}, 1_000
    assert_receive {:clip_command, ^provider, {:audio, _}, _}, 1_000
  end

  test "an accepted in-flight chunk is counted when a hold cancels its pending job" do
    ctx = PlayedRoom.room()
    PlayedRoom.speak(ctx)
    assert_receive {:allocated, provider, _}, 1_000
    assert_receive {:clip_command, ^provider, {:audio, _}, from}, 1_000
    [job] = Map.values(:sys.get_state(ctx.capability).clips)

    lifetime =
      GenServer.whereis(
        CallEngine.Speech.CapabilityTree.address({job.job, CallEngine.Speech.ClipLifetime})
      )

    room = ctx.authority
    :ok = :sys.suspend(lifetime)
    :erlang.trace(room, true, [:receive])

    try do
      assert :ok = CallEngine.Capability.SpeechToSpeech.hold(ctx.capability)

      assert_receive {:trace, ^room, :receive,
                      {:vxpipe_sts_clip_result, _, _, {:error, :revoked}}},
                     1_000

      # Let the room process cancellation before the accepted reply arrives.
      _ = :sys.get_state(room)
      GenServer.reply(from, :ok)

      assert_receive {:test_archive_fact,
                      %{
                        kind: :usage_observed,
                        payload: %{
                          "capability" => "speech_to_text",
                          "measurement" => %{"unit" => "samples", "quantity" => 320}
                        }
                      }},
                     1_000

      assert_receive {:test_archive_fact, %{kind: :agent_transcript_unavailable}}, 1_000
    after
      :ok = :sys.resume(lifetime)
    end

    refute_received {:vxpipe_event, %TextOutput{}}
  end
end
