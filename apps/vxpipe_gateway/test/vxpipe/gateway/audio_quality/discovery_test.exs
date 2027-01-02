defmodule Vxpipe.Gateway.AudioQuality.DiscoveryTest do
  use ExUnit.Case, async: false

  alias Vxpipe.CallEngine.AudioQuality.Live
  alias Vxpipe.Gateway.AudioQuality.Observer

  @identity %{tenant_id: "tenant", call_id: "call", room_id: "room", incarnation_id: "current"}
  @scope {"tenant", "call", "room", "current"}

  test "live registration remains available while archive writers are busy" do
    writers = Vxpipe.CallEngine.ArchiveWriterTaskSupervisor
    :ok = :sys.suspend(writers)

    try do
      observer = start_observing()
      assert [_, _] = GenServer.call(observer.pid, :audio_quality_snapshot, 1_000)
      assert [_, _] = Live.snapshots(@scope, 3)
      Observer.finish(observer)
    after
      :sys.resume(writers)
    end
  end

  test "a stalled discovery service cannot block the final report" do
    registry = Process.whereis(Live)
    :ok = :sys.suspend(registry)

    try do
      observer = start_observing()
      Observer.finish(observer)
      assert_receive {:sample, %{final: true, received: 1}}, 1_000
    after
      :sys.resume(registry)
    end
  end

  test "an observer rejoins after discovery restarts without losing the live counters" do
    observer = start_observing()
    _ = :sys.get_state(observer.pid)
    assert [_, _] = Live.snapshots(@scope, 3)

    supervisor = Vxpipe.CallEngine.Supervisor
    :ok = Supervisor.terminate_child(supervisor, Live)
    {:ok, _} = Supervisor.restart_child(supervisor, Live)
    {ref, members} = :pg.monitor(Live, @scope)

    try do
      pid = observer.pid

      unless pid in members do
        assert_receive {^ref, :join, @scope, [^pid]}, 2_000
      end

      assert Enum.any?(Live.snapshots(@scope, 3), &(&1.received == 1))
    after
      :pg.demonitor(Live, ref)
      Observer.finish(observer)
    end
  end

  def write(owner, %{snapshot: snapshot}) do
    send(owner, {:sample, snapshot})
    :ok
  end

  defp start_observing do
    {:ok, archive} =
      Vxpipe.CallEngine.Archive.Supervisor.open(
        writer: {__MODULE__, self()},
        source: self(),
        maximum_pending_facts: 4,
        retry_delay_ms: 1,
        drain_timeout_ms: 2_000
      )

    :ok = Vxpipe.CallEngine.AudioQuality.register(@identity, "current", archive)

    observer =
      Observer.start(
        Map.put(@identity, :participant_id, "caller"),
        "leg",
        {:sip, :pcmu},
        :network
      )

    Observer.packet(observer, 12, 1, 0, 0)
    observer
  end
end
