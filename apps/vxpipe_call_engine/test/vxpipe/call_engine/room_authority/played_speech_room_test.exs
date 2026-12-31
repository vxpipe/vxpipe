defmodule Vxpipe.CallEngine.RoomAuthority.PlayedSpeechRoomTest do
  use ExUnit.Case, async: false
  @moduletag :capture_log

  alias Vxpipe.CallEngine.TestPlayedSpeechRoom, as: PlayedRoom
  alias Vxpipe.CallEngine.Capability.SpeechToSpeech.Tree

  test "a room becomes ready with its bounded agent supervisor and no idle transcription session" do
    ctx = PlayedRoom.room()
    assert is_pid(ctx.capability)
    jobs = Tree.clip_jobs(ctx.capability)
    assert is_pid(jobs)
    assert %{active: 0} = DynamicSupervisor.count_children(jobs)
    refute_received {:allocated, _, _}
  end

  test "room allocations preserve the ordered provider history handoff" do
    ctx = PlayedRoom.room()
    assert :sys.get_state(ctx.capability).room_history_barrier?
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
