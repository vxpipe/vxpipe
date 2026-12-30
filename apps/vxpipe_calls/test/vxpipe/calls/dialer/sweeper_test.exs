defmodule Vxpipe.Calls.Dialer.SweeperTest do
  use ExUnit.Case, async: true
  alias Vxpipe.Calls.Dialer.Sweeper

  @now ~U[2026-12-29 12:00:00.000000Z]
  test "the Calls supervisor installs only a configured private sweeper" do
    opts = [repository: {__MODULE__, self()}]
    refute Enum.any?(Vxpipe.Calls.Application.child_specs([]), &match?({Sweeper, _}, &1))
    assert {Sweeper, opts} in Vxpipe.Calls.Application.child_specs(dialer: opts)
  end

  @tag :capture_log
  test "on startup and after an adapter error, retry in bounded batches without losing cleanup" do
    state = start_supervised!({Agent, fn -> [:unavailable, 2, 1, 0] end})
    observer = self()

    worker =
      start_supervised!(
        {Sweeper,
         [
           name: nil,
           repository: {__MODULE__, {state, observer}},
           now: fn -> @now end,
           batch_size: 2,
           recover: fn run -> send(observer, {:recover, run}) end
         ]}
      )

    assert_receive {:attempt, :unavailable}, 1000
    assert_receive {:attempt, 2}, 2000
    assert_receive {:attempt, 1}, 1000
    assert_receive {:recover, :owner_lost}, 1000
    assert :ok = Sweeper.sweep(worker)
    assert_received {:attempt, 0}
    assert Sweeper.backoff(1) < Sweeper.backoff(2)
    assert Sweeper.backoff(50) <= 5_000
  end

  test "new deadlines wake a running sweeper independent of the fallback interval" do
    state = start_supervised!({Agent, fn -> [0, 0] end})

    worker =
      start_supervised!(
        {Sweeper, [name: nil, repository: {__MODULE__, {state, self()}}, now: fn -> @now end]}
      )

    assert_receive {:attempt, 0}, 1000
    Sweeper.schedule(worker, @now)
    assert_receive {:attempt, 0}, 1000
  end

  @tag :capture_log
  test "an unreachable owner cannot block recovery of the rest of the batch" do
    observer = self()
    state = start_supervised!({Agent, fn -> [0, 0] end})

    recover = fn
      :owner_lost -> raise "owner unavailable"
      :next -> send(observer, :recovered)
    end

    worker =
      start_supervised!(
        {Sweeper,
         [
           name: nil,
           repository: {__MODULE__, {state, observer}},
           now: fn -> @now end,
           recover: recover
         ]}
      )

    assert_receive {:attempt, 0}, 1000
    _ = :sys.get_state(worker)
    assert_received :recovered
  end

  test "a backlog of full batches warns once and catches up without the fallback delay" do
    batches = start_supervised!({Agent, fn -> [2, 2, 1] end})

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        worker =
          start_supervised!(
            {Sweeper,
             [
               name: nil,
               repository: {__MODULE__, {:backlog, batches, self()}},
               batch_size: 2,
               now: fn -> @now end
             ]}
          )

        assert_receive {:attempt, 1}, 1_000
        _ = :sys.get_state(worker)
        Agent.update(batches, fn _ -> [2, 1] end)
        :ok = Sweeper.sweep(worker)
        assert_receive {:attempt, 1}, 1_000
        _ = :sys.get_state(worker)
      end)

    assert length(:binary.matches(log, "Flow dialer deletion is overdue")) == 2
  end

  def purge({:backlog, state, observer}, @now, limit), do: purge({state, observer}, @now, limit)

  def purge({state, observer}, @now, limit) do
    result = Agent.get_and_update(state, fn [first | rest] -> {first, rest} end)
    send(observer, {:attempt, result})
    if result == :unavailable, do: raise("database disconnected")
    assert result <= limit
    {:ok, result}
  end

  def next_expiration({:backlog, state, _}) do
    deadline =
      Agent.get(state, fn
        [] -> nil
        _ -> DateTime.add(@now, -10)
      end)

    {:ok, deadline}
  end

  def next_expiration(_), do: {:ok, nil}
  def abandoned(_, @now, _), do: {:ok, [:owner_lost, :next]}
end
