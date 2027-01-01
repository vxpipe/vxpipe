defmodule Vxpipe.CallEngine.Speech.ClipAdmissionTest do
  use ExUnit.Case, async: true
  @moduletag :capture_log

  alias Vxpipe.CallEngine.Speech.{CapabilityTree, ClipAdmission, ClipJob, ClipLifetime}

  setup do
    jobs = start_supervised!(ClipJob.supervisor_spec())
    name = CapabilityTree.address({self(), :admission})
    server = start_supervised!({ClipAdmission, name: name, jobs: jobs})
    %{server: server, jobs: jobs, name: name}
  end

  test "an idle reservation through the agent's registered queue expires without a result", %{
    name: name,
    server: server,
    jobs: jobs
  } do
    ref = make_ref()
    ClipAdmission.reserve(name, ref, deadline(350))
    assert_receive {:vxpipe_sts_clip_reserved, ^server, ^ref, {:ok, job}}, 1_000
    monitor = Process.monitor(job)
    assert_receive {:DOWN, ^monitor, :process, ^job, _}, 1_000
    ClipLifetime.cancel(job, ref)
    refute_received {:vxpipe_clip, ^job, _}
    assert {_fresh, _other} = reserve(server)
    assert DynamicSupervisor.count_children(jobs).active == 1
  end

  test "an abandoned reservation accepts cancellation only for its own clip", %{server: server} do
    {ref, job} = reserve(server)
    lifetime = CapabilityTree.address({job, ClipLifetime})
    monitor = Process.monitor(job)
    ClipLifetime.cancel(job, make_ref())
    _ = :sys.get_state(GenServer.whereis(lifetime))
    ClipLifetime.cancel(job, ref)
    assert_receive {:DOWN, ^monitor, :process, ^job, _}, 1_000
    refute_received {:vxpipe_clip, ^job, _}
  end

  test "a retiring slot is retried only within the next clip's budget", %{
    server: server,
    jobs: jobs
  } do
    {first, job} = reserve(server)
    reserve(server)
    assert DynamicSupervisor.count_children(jobs).active == 2

    next = make_ref()
    ClipAdmission.reserve(server, next, deadline(3_000))
    _ = :sys.get_state(server)
    refute_received {:vxpipe_sts_clip_reserved, ^server, ^next, _}
    ClipLifetime.cancel(job, first)
    assert_receive {:vxpipe_sts_clip_reserved, ^server, ^next, {:ok, other}}, 1_000
    assert other != job
    assert DynamicSupervisor.count_children(jobs).active == 2

    last = make_ref()
    ClipAdmission.reserve(server, last, deadline(200))
    assert_receive {:vxpipe_sts_clip_reserved, ^server, ^last, {:error, :timeout}}, 1_000
    refute_received {:vxpipe_clip, _, _}
  end

  test "a newly arriving reply cannot overtake the one waiting for a slot", %{server: server} do
    {ref, job} = reserve(server)
    reserve(server)
    waiting = make_ref()
    latest = make_ref()
    ClipAdmission.reserve(server, waiting, deadline(3_000))
    _ = :sys.get_state(server)
    :ok = :sys.suspend(server)

    try do
      ClipAdmission.reserve(server, latest, deadline(3_000))
      monitor = Process.monitor(job)
      ClipLifetime.cancel(job, ref)
      assert_receive {:DOWN, ^monitor, :process, ^job, _}, 1_000
    after
      :ok = :sys.resume(server)
    end

    assert_receive {:vxpipe_sts_clip_reserved, ^server, first, {:ok, other}}, 1_000
    assert first == waiting
    ClipLifetime.cancel(other, waiting)
    assert_receive {:vxpipe_sts_clip_reserved, ^server, ^latest, {:ok, _}}, 1_000
  end

  test "a stopped supervisor cannot block the owner or start a late reservation", %{
    server: server,
    jobs: jobs
  } do
    :ok = :sys.suspend(jobs)
    ref = make_ref()

    try do
      ClipAdmission.reserve(server, ref, deadline(250))
      assert_receive {:vxpipe_sts_clip_reserved, ^server, ^ref, {:error, :timeout}}, 1_000
    after
      :ok = :sys.resume(jobs)
    end

    assert DynamicSupervisor.count_children(jobs).active == 0
    refute_received {:vxpipe_sts_clip_reserved, ^server, ^ref, _}
  end

  defp reserve(server) do
    ref = make_ref()
    ClipAdmission.reserve(server, ref, deadline(4_000))
    assert_receive {:vxpipe_sts_clip_reserved, ^server, ^ref, {:ok, job}}, 1_000
    {ref, job}
  end

  defp deadline(ms), do: System.monotonic_time(:millisecond) + ms
end
