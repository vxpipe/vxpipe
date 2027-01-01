defmodule Vxpipe.Persistence.Integration.UsageTransactionTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Vxpipe.CallEngine.Usage.{ProviderContext, TelephonyAttempt}
  alias Vxpipe.Persistence.{Repo, UsageStore}
  alias Vxpipe.Persistence.Test.UsageFixture

  @moduletag :integration

  setup do
    :ok = Sandbox.checkout(Repo, sandbox: false)
    tenant = UsageFixture.tenant(Base.encode16(:crypto.strong_rand_bytes(8)))
    on_exit(fn -> Sandbox.unboxed_run(Repo, fn -> Repo.delete!(tenant) end) end)
    %{first: observation(tenant), other: observation(tenant)}
  end

  test "a usage write serializes only writers on the same call", %{first: first, other: other} do
    sup = start_supervised!({Task.Supervisor, name: __MODULE__.Transactions})

    # A duplicate would also block on the unique observation or amount index.
    # A new attempt on this call must wait on the call row itself.
    same_call = %{first | id: Ecto.UUID.generate(), attempt_id: Ecto.UUID.generate()}

    assert {:ok, :done} =
             Repo.transaction(fn ->
               assert {:ok, _} = UsageStore.store_usage_observation(Repo, first)

               assert {:ok, {:ok, _}} = concurrent_write(sup, other)
               assert :lock_not_available = concurrent_write(sup, same_call)
               :done
             end)

    assert {:ok, _} = UsageStore.store_usage_observation(Repo, same_call)

    assert {:ok, amounts} = UsageStore.fetch_usage_amounts(Repo, first.tenant_id, first.call_id)

    assert Enum.sort(Enum.map(amounts, & &1.attempt_id)) ==
             Enum.sort([first.attempt_id, same_call.attempt_id])

    assert {:ok, [amount]} = UsageStore.fetch_usage_amounts(Repo, other.tenant_id, other.call_id)
    assert amount.attempt_id == other.attempt_id
  end

  test "a waiting delta settles against the previous writer's commit", %{first: initial} do
    sup = start_supervised!({Task.Supervisor, name: __MODULE__.Transactions})
    parent = self()
    first = %{initial | measurement: %{initial.measurement | quantity: 10}}

    second = %{
      initial
      | id: Ecto.UUID.generate(),
        measurement: %{initial.measurement | quantity: 15}
    }

    assert {:ok, []} = UsageStore.fetch_usage_amounts(Repo, first.tenant_id, first.call_id)

    {:ok, waiter} =
      Repo.transaction(fn ->
        assert [1, 0, 0] = measured_write(first)

        assert {:ok, [before]} =
                 UsageStore.fetch_usage_amounts(Repo, first.tenant_id, first.call_id)

        assert before.quantity == 10
        assert before.observation_ids == [first.id]

        task =
          Task.Supervisor.async(sup, fn ->
            Sandbox.unboxed_run(Repo, fn ->
              Repo.transaction(fn ->
                Repo.query!("SET LOCAL lock_timeout = '4s'")
                [[pid]] = Repo.query!("SELECT pg_backend_pid()").rows
                send(parent, {:writing, pid})
                measured_write(second)
              end)
            end)
          end)

        assert_receive {:writing, pid}, 2_000
        assert_blocked(pid, System.monotonic_time(:millisecond) + 2_000)
        task
      end)

    assert {:ok, [0, 1, 0]} = Task.await(waiter, 5_000)

    assert {:ok, [after_commit]} =
             UsageStore.fetch_usage_amounts(Repo, first.tenant_id, first.call_id)

    assert after_commit.quantity == 25
    assert after_commit.observation_ids == [first.id, second.id]
  end

  defp assert_blocked(pid, deadline) do
    unless Repo.query!("SELECT pg_backend_pid() = ANY(pg_blocking_pids($1))", [pid]).rows == [
             [true]
           ] do
      assert System.monotonic_time(:millisecond) < deadline,
             "second writer never waited for the call"

      assert_blocked(pid, deadline)
    end
  end

  defp measured_write(observation) do
    sql = """
    SELECT n_tup_ins, n_tup_upd, n_tup_del FROM pg_stat_xact_user_tables
    WHERE relname = 'usage_amounts' AND schemaname = current_schema()
    """

    [before] = Repo.query!(sql).rows
    assert {:ok, _} = UsageStore.store_usage_observation(Repo, observation)
    [counts] = Repo.query!(sql).rows
    Enum.zip_with(counts, before, &-/2)
  end

  defp concurrent_write(sup, observation) do
    sup
    |> Task.Supervisor.async(fn -> write(observation) end)
    |> Task.await(3_000)
  end

  defp write(observation) do
    Sandbox.unboxed_run(Repo, fn ->
      Repo.transaction(fn ->
        Repo.query!("SET LOCAL lock_timeout = '350ms'")
        UsageStore.store_usage_observation(Repo, observation)
      end)
    end)
  rescue
    error in Postgrex.Error -> error.postgres.code
  end

  defp observation(tenant) do
    now = DateTime.utc_now()

    call =
      UsageFixture.call(tenant, Ecto.UUID.generate(), Ecto.UUID.generate(), "rinc-usage", now)

    identity = %{
      tenant_id: tenant.key,
      call_id: call.public_id,
      room_id: call.room_id,
      incarnation_id: call.incarnation_id,
      participant_id: "caller"
    }

    {:ok, provider} = ProviderContext.new(name: "fixture")
    {:ok, _, [usage]} = TelephonyAttempt.start(identity, Ecto.UUID.generate(), provider, now)
    usage
  end
end
