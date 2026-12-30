defmodule Vxpipe.Persistence.Dialer.RetentionTest do
  use Vxpipe.Persistence.DataCase, async: false

  alias Vxpipe.Calls.Dialer.Sweeper
  alias Vxpipe.Calls.PublicId
  alias Vxpipe.Persistence.Dialer.Store
  alias Vxpipe.Persistence.Schema.{Call, DialerRun}
  alias Vxpipe.Persistence.Test.{DataRequestRegistration, DialerFixture}

  @created ~U[2026-12-29 12:00:00.002813Z]
  @deadline DateTime.add(@created, 3600)
  @moduletag capture_log: true

  test "one delete only consumes the oldest locked batch" do
    tenant = PublicId.tenant_key()

    ids =
      for offset <- 1..7 do
        # Arrange insertions and deadlines in the same order.
        ctx = DialerFixture.active(tenant, now: DateTime.add(@created, offset))
        ctx.run.id
      end

    now = DateTime.add(@deadline, 10)
    assert {:ok, 2} = Store.purge(Repo, now, 2)

    assert Enum.map(Repo.all(DialerRun), & &1.id) |> Enum.sort() ==
             ids |> Enum.drop(2) |> Enum.sort()
  end

  test "a restarted pair of workers catches up in bounded batches after an unavailable store" do
    tenant = DataRequestRegistration.tenant("Private")
    %{call: ordinary} = DataRequestRegistration.create(tenant)
    assert DateTime.before?(ordinary.created_at, @created)

    old =
      for state <- [:hangup, :failed, :abandoned, :stopping, :active] do
        ctx = DialerFixture.active(tenant.key, now: @created)
        advance(ctx, state)
        ctx
      end

    [previous | _] = old
    now = DateTime.add(@deadline, -10)
    # This run is still negotiating. It has not superseded the previous review.
    scope = previous.scope
    {:ok, prepared} = Store.issue(Repo, scope, previous.run.draft, now)
    {:ok, newer, :new} = Store.reserve(Repo, scope, prepared.id, "next-owner", now)
    {:ok, active} = Store.activate(Repo, newer, PublicId.uuid(), PublicId.uuid(), now)
    other = DialerFixture.active(PublicId.tenant_key(), now: now)
    before = DateTime.add(@deadline, -1, :microsecond)
    first = start_supervised!({Sweeper, [repository: {Store, Repo}, now: fn -> before end]})
    _ = :sys.get_state(first)

    for ctx <- old do
      assert {:ok, _} = Store.fetch(Repo, ctx.scope, ctx.run.id, before)
    end

    ref = Process.monitor(first)
    :ok = stop_supervised(Sweeper)
    assert_receive {:DOWN, ^ref, :process, ^first, _}

    for ctx <- old do
      assert {:error, :not_found} = Store.fetch(Repo, ctx.scope, ctx.run.id, @deadline)
      assert {:error, :not_found} = Store.renew(Repo, ctx.scope, ctx.run.id, @deadline)
      assert Repo.get(DialerRun, ctx.run.id)
    end

    a = restart(:a)
    b = restart(:b)
    assert_receive {:failed, ^a}, 1_000
    assert_receive {:failed, ^b}, 1_000
    assert_receive {:retrying, ^a}, 2_000
    assert_receive {:retrying, ^b}, 2_000

    # Both processes have reached the same overdue batch, before either deletes.
    send(a, :proceed)
    send(b, :proceed)
    drain(length(old))
    :ok = Sweeper.sweep(a)
    :ok = Sweeper.sweep(b)

    later = DateTime.add(@deadline, 1)

    for ctx <- old do
      refute Repo.get(DialerRun, ctx.run.id)
      assert {:error, :not_found} = Store.reserve(Repo, ctx.scope, ctx.run.id, "replay", later)
      assert {:error, :not_found} = Store.finish(Repo, ctx.run, :hangup, later)
    end

    assert {:ok, ^active} = Store.fetch(Repo, scope, newer.id, later)
    assert {:ok, _} = Store.fetch(Repo, other.scope, other.run.id, later)
    assert Repo.get!(Call, ordinary.id).public_id == ordinary.public_id
    assert {:ok, 0} = Store.purge(Repo, later, 10)
  end

  defp advance(_, :active), do: :ok

  defp advance(ctx, :stopping) do
    assert {:ok, %{state: :stopping}} =
             Store.stop(Repo, ctx.scope, ctx.run.id, :hangup, DateTime.add(@created, 2))
  end

  defp advance(ctx, reason) do
    assert {:ok, %{state: :ended, reason: ^reason}} =
             Store.finish(Repo, ctx.run, reason, DateTime.add(@created, 45))
  end

  defp restart(id) do
    counter = :atomics.new(1, [])

    start_supervised!(
      {Sweeper,
       [
         name: nil,
         repository: {__MODULE__, {self(), counter}},
         now: fn -> @deadline end,
         batch_size: 2
       ]},
      id: id
    )
  end

  def purge({test, counter}, @deadline, 2) do
    case :atomics.add_get(counter, 1, 1) do
      1 ->
        send(test, {:failed, self()})
        {:error, :unavailable}

      2 ->
        send(test, {:retrying, self()})

        receive do
          :proceed -> batch(test)
        after
          3_000 -> {:error, :unavailable}
        end

      _ ->
        batch(test)
    end
  end

  defp batch(test) do
    {:ok, count} = result = Store.purge(Repo, @deadline, 2)
    if count > 0, do: send(test, {:deleted, count})
    result
  end

  defp drain(0), do: :ok

  defp drain(left) do
    assert_receive {:deleted, count}, 1_000
    assert count in 1..2
    assert count <= left
    drain(left - count)
  end

  def next_expiration(_), do: Store.next_expiration(Repo)
  def abandoned(_, now, limit), do: Store.abandoned(Repo, now, limit)
end
