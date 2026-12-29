defmodule Vxpipe.Persistence.Integration.DialerConcurrencyTest do
  use ExUnit.Case, async: false
  import Ecto.Query
  alias Ecto.Adapters.SQL.Sandbox
  alias Vxpipe.Calls.Dialer.{Draft, Scope}
  alias Vxpipe.Calls.PublicId
  alias Vxpipe.Persistence.{Dialer.Store, Repo, Schema.DialerRun}
  @moduletag :integration
  @now ~U[1971-02-01 01:02:03.000000Z]

  setup do
    :ok = Sandbox.checkout(Repo, sandbox: false)
    tenant = PublicId.tenant_key()

    on_exit(fn ->
      :ok = Sandbox.checkout(Repo, sandbox: false)
      Repo.delete_all(from(r in DialerRun, where: r.tenant_key == ^tenant))
      Sandbox.checkin(Repo)
    end)

    draft = %Draft{
      tenant_key: tenant,
      flow_id: "1",
      user_id: PublicId.uuid(),
      session_id: PublicId.uuid(),
      revision: 1,
      source_digest: String.duplicate("d", 64),
      binding_digest: :crypto.hash(:sha256, "draft"),
      max_duration_ms: 60_000,
      caller_number: nil
    }

    %{draft: draft}
  end

  test "only one connection wins across different attempts and a rejected replay cannot ring later",
       %{draft: draft} do
    tabs = for i <- 1..2, do: issue(%{draft | flow_id: to_string(i)})

    results =
      race(tabs, fn {scope, id} -> Store.reserve(Repo, scope, id, scope.flow_id, @now) end)

    assert [{:ok, winner, :new}] = Enum.filter(results, &match?({:ok, _, :new}, &1))
    assert {:error, :preview_in_progress} in results
    {loser, id} = Enum.find(tabs, fn {_, id} -> id != winner.id end)
    assert {:ok, _} = Store.finish(Repo, winner, :hangup, @now)
    assert {:error, :preview_in_progress} = Store.reserve(Repo, loser, id, "late", @now)
  end

  test "two nodes starting one attempt share the run and competing sweepers delete it once", %{
    draft: draft
  } do
    {scope, id} = issue(draft)
    results = race(["a", "b"], fn owner -> Store.reserve(Repo, scope, id, owner, @now) end)

    assert [{:ok, new, :new}, {:ok, existing, :existing}] =
             Enum.sort_by(results, &elem(&1, 2), :desc)

    assert existing == new

    assert [{:ok, 0}, {:ok, 1}] =
             Enum.sort(race(["a", "b"], fn _ -> Store.purge(Repo, new.expires_at, 1) end))

    refute Repo.get(DialerRun, id)
  end

  defp issue(draft) do
    scope =
      struct(
        Scope,
        Map.put(Map.from_struct(draft), :editor_digest, :crypto.strong_rand_bytes(32))
      )

    {:ok, prep} = Store.issue(Repo, scope, draft, @now)
    {scope, prep.id}
  end

  defp race(inputs, operation) do
    owner = self()

    workers =
      for input <- inputs do
        start_supervised!(
          {Task,
           fn ->
             :ok = Sandbox.checkout(Repo, sandbox: false)
             send(owner, {:ready, self()})

             receive do
               :go -> send(owner, {:done, self(), operation.(input)})
             end

             Sandbox.checkin(Repo)
           end},
          id: make_ref()
        )
      end

    for pid <- workers, do: assert_receive({:ready, ^pid}, 3_000)
    for pid <- workers, do: send(pid, :go)

    for pid <- workers do
      assert_receive {:done, ^pid, result}, 5_000
      result
    end
  end
end
