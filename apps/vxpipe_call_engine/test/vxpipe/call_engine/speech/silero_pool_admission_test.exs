defmodule Vxpipe.CallEngine.Speech.Silero.PoolAdmissionTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Speech.Silero.{Lease, Pool}

  setup do
    start_supervised!({Pool, name: __MODULE__, budget: %{workers: 1}, leases_per_worker: 1})
    :ok
  end

  test "reserves at most the pool limit and rejects a stale release after reuse" do
    assert {:ok, lease} = reserve()
    assert {:error, :busy} = reserve()
    assert :ok = Pool.close(lease)
    assert {:ok, next} = reserve()
    assert {:error, :unknown_lease} = Pool.close(lease)
    assert %{admitted: 1, admission_limit: 1} = Pool.status(__MODULE__)
    assert :ok = Pool.close(next)
  end

  test "only the owner can close its allocation" do
    assert {:ok, lease} = reserve()
    assert {:error, :unknown_lease} = Task.async(fn -> Pool.close(lease) end) |> Task.await()
    assert :ok = Pool.close(lease)
  end

  test "reclaims credits after the allocation owner exits" do
    parent = self()

    owner =
      spawn(fn ->
        {:ok, lease} = reserve()
        send(parent, {:reserved, lease})

        receive do
          :finish -> :ok
        end
      end)

    assert_receive {:reserved, lease}
    # The dispatcher acknowledges processing the owner's monitor signal through status.
    monitor = Process.monitor(owner)
    send(owner, :finish)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :normal}
    assert_eventually_released(lease, 50)
    assert {:ok, _} = reserve()
  end

  defp assert_eventually_released(lease, left) when left > 0 do
    case Pool.status(__MODULE__) do
      %{admitted: 0} -> :ok
      _ -> assert_eventually_released(lease, left - 1)
    end
  end

  test "a blocked dispatcher keeps an unsubmitted offer charged after owner death" do
    pool = Process.whereis(__MODULE__)
    parent = self()
    :ok = :sys.suspend(pool)

    try do
      owner =
        start_supervised!(
          {Task,
           fn ->
             {:ok, _lease} = Lease.offer(__MODULE__, make_ref())
             send(parent, {:offered, self()})

             receive do
               :finish -> :ok
             end
           end}
        )

      assert_receive {:offered, ^owner}, 1_000
      assert_charged_after_exit(owner)
    after
      :sys.resume(pool)
    end

    send(pool, :sweep_offers)
    assert %{admitted: 0} = Pool.status(pool)
    assert {:ok, _} = reserve()
  end

  test "a blocked dispatcher keeps a queued adoption charged after owner death" do
    pool = Process.whereis(__MODULE__)
    parent = self()
    gate = make_ref()

    # Pause on receipt, before adoption installs the monitor. An earlier periodic
    # sweep can only see a live owner, so this case cannot become an abandoned offer.
    pause = fn
      ^gate, {:in, {:"$gen_call", _, {:adopt, lease, _}}}, _ ->
        send(parent, {:adopting, lease.owner})

        receive do
          ^gate -> lease.token
        after
          5_000 -> :done
        end

      token, {:in, {{:lease_down, token}, _, :process, _, _}}, _ when is_reference(token) ->
        send(parent, {:owner_down, gate})
        :done

      token, _, _ ->
        token
    end

    :ok = :sys.install(pool, {pause, gate})
    owner = start_supervised!({Task, &reserve/0})

    try do
      assert_receive {:adopting, ^owner}, 1_000
      assert_charged_after_exit(owner)
    after
      send(pool, gate)
    end

    # A status request alone can arrive ahead of the dead owner's monitor signal.
    assert_receive {:owner_down, ^gate}, 2_000
    assert %{admitted: 0} = Pool.status(pool)
    assert {:ok, _} = reserve()
  end

  defp assert_charged_after_exit(owner) do
    monitor = Process.monitor(owner)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :killed}, 1_000
    for _ <- 1..20, do: assert({:error, :busy} = reserve())
  end

  test "a timed-out offer remains charged until a resumed dispatcher reclaims it" do
    pool = Process.whereis(__MODULE__)
    :sys.suspend(pool)

    try do
      deadline = System.monotonic_time(:millisecond) + 30
      assert {:error, :model_unavailable} = Pool.reserve(make_ref(), deadline, __MODULE__)
      for _ <- 1..12, do: assert({:error, :busy} = reserve())
    after
      :sys.resume(pool)
    end

    assert %{admitted: 0} = Pool.status(pool)
    assert {:ok, _} = reserve()
  end

  test "explicit close respects its deadline and still releases the lease after resumption" do
    {:ok, lease} = reserve()
    :sys.suspend(lease.pool)

    try do
      deadline = System.monotonic_time(:millisecond) + 30
      assert {:error, :close_timeout} = Pool.close(lease, deadline)
    after
      :sys.resume(lease.pool)
    end

    assert %{admitted: 0} = Pool.status(lease.pool)
    assert {:ok, _} = reserve()
  end

  test "refuses expired preparation before reserving capacity" do
    assert {:error, :model_unavailable} =
             Pool.reserve(make_ref(), System.monotonic_time(:millisecond) - 1, __MODULE__)

    assert %{admitted: 0} = Pool.status(__MODULE__)
  end

  defp reserve,
    do: Pool.reserve(make_ref(), System.monotonic_time(:millisecond) + 5_000, __MODULE__)
end
