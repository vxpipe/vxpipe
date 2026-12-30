defmodule Vxpipe.Console.Integration.FlowDialerNodesTest do
  use ExUnit.Case, async: false

  import Vxpipe.Console.Test.FlowDialer,
    only: [make_offer: 0, connect: 3, press: 4, wait_until: 3]

  alias Vxpipe.Console.Test.FlowDialerNode
  alias Vxpipe.Persistence.Repo

  @moduletag integration: true, capture_log: true, timeout: 120_000

  setup_all do
    if is_nil(Process.whereis(Repo)), do: start_supervised!(Repo)
    database = "vxpipe_dialer_nodes_" <> String.replace(Ecto.UUID.generate(), "-", "")
    repo = Repo.config() |> Keyword.delete(:url) |> Keyword.put(:database, database)
    :ok = Ecto.Adapters.Postgres.storage_up(repo)
    on_exit(fn -> :ok = Ecto.Adapters.Postgres.storage_down(repo) end)
    engine = Application.fetch_env!(:vxpipe_call_engine, Vxpipe.CallEngine.Application)

    peers =
      for index <- [0, 1] do
        peer =
          start_supervised!(%{
            id: {:dialer_peer, index},
            start:
              {:peer, :start_link,
               [
                 %{
                   name: :peer.random_name(~c"dialer"),
                   longnames: true,
                   host: ~c"127.0.0.1",
                   connection: :standard_io,
                   args: [
                     ~c"+S",
                     ~c"2:2",
                     ~c"-kernel",
                     ~c"inet_dist_use_interface",
                     ~c"{127,0,0,1}",
                     ~c"-pa" | :code.get_path()
                   ]
                 }
               ]},
            restart: :temporary
          })

        name = :peer.call(peer, FlowDialerNode, :boot, [repo, engine, index], 60_000)
        {peer, name}
      end

    [{a, first}, {b, second}] = peers
    refute first == second
    assert :peer.call(a, Node, :connect, [second])
    assert [^first] = :peer.call(b, Node, :list, [])
    %{one: a, two: b}
  end

  setup %{one: a} do
    %{scope: :peer.call(a, FlowDialerNode, :editor, [])}
  end

  test "only one tab reserves across nodes and the other node routes back to the owner", ctx do
    other = %{ctx.scope | editor_digest: :crypto.strong_rand_bytes(32)}
    first = prepare(ctx.one, ctx.scope)
    second = prepare(ctx.two, other)
    tickets = [{ctx.one, ctx.scope, first}, {ctx.two, other, second}]

    results =
      tickets
      |> Task.async_stream(
        fn {peer, scope, id} ->
          {call(peer, :start, [scope, id]), peer, scope, id}
        end,
        ordered: false,
        max_concurrency: 2,
        timeout: 20_000
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert [{{:ok, run}, owner, scope, id}] =
             Enum.filter(results, &match?({{:ok, _}, _, _, _}, &1))

    assert [{{:error, :preview_in_progress}, remote, loser, denied}] =
             Enum.reject(results, &match?({{:ok, _}, _, _, _}, &1))

    assert {:ok, replay} = call(remote, :start, [scope, id])
    assert replay.run_id == run.run_id
    assert {:error, :not_found} = call(remote, :status, [loser, id])
    assert {:error, :not_found} = call(remote, :stop, [loser, id, :hangup])
    await(remote, scope, id, :awaiting_offer)
    {client, channel, offer} = make_offer()
    {:ok, answer} = call(remote, :offer, [scope, id, offer])
    connect(client, channel, answer)
    %{activation_id: activation} = await(remote, scope, id, :connected)
    assert {:ok, renewed} = call(remote, :renew, [scope, id])
    assert renewed.expires_at == run.expires_at
    partition(owner, remote, scope, id, renewed, loser)
    command = press(run, activation, 1, "1")
    assert {:ok, %{status: :applied}} = call(remote, :press, [scope, id, command])
    assert {:ok, %{status: :applied}} = call(owner, :key_status, [scope, id, command.command_id])
    assert {:ok, %{inspection: live}} = call(remote, :observe, [scope, id, nil])
    assert live.call.latest_variable_revision == 1
    assert {:error, :not_found} = call(owner, :observe, [loser, id, nil])
    assert {:ok, _} = call(remote, :stop, [scope, id, :hangup])
    assert %{run: %{reason: :hangup}} = await(remote, scope, id, :ended)
    assert {:ok, %{inspection: final}} = call(remote, :observe, [scope, id, nil])
    assert final.call.latest_variable_revision == 1
    assert {:error, :preview_in_progress} = call(remote, :start, [loser, denied])
    fresh = prepare(remote, loser)
    assert {:ok, redial} = call(remote, :start, [loser, fresh])
    refute redial.run_id == run.run_id
    await(owner, loser, fresh, :awaiting_offer)
    assert {:ok, _} = call(owner, :stop, [loser, fresh, :cancelled])
    await(owner, loser, fresh, :ended)
  end

  test "the other node can retire a crashed owner and admit a fresh run", %{
    one: owner,
    two: remote,
    scope: scope
  } do
    id = prepare(remote, scope)
    {:ok, run} = call(owner, :start, [scope, id])
    await(remote, scope, id, :awaiting_offer)
    {client, channel, offer} = make_offer()
    {:ok, answer} = call(remote, :offer, [scope, id, offer])
    connect(client, channel, answer)
    await(remote, scope, id, :connected)
    assert :ok = :peer.call(owner, FlowDialerNode, :crash_owner, [run.run_id])
    assert {:error, :owner_lost} = call(remote, :renew, [scope, id])
    assert %{run: %{reason: :owner_lost}} = await(remote, scope, id, :ended)
    assert {:ok, %{state: :ended}} = call(remote, :start, [scope, id])
    assert {:error, :not_found} = call(owner, :observe, [scope, id, nil])
    fresh = prepare(remote, scope)
    {:ok, redial} = call(remote, :start, [scope, fresh])
    refute redial.run_id == run.run_id
    await(owner, scope, fresh, :awaiting_offer)
    assert {:ok, _} = call(owner, :stop, [scope, fresh, :cancelled])
    await(owner, scope, fresh, :ended)
  end

  defp partition(owner, remote, scope, id, renewed, loser) do
    name = :peer.call(owner, :erlang, :node, [])
    assert Atom.to_string(name) == renewed.owner
    assert :peer.call(remote, Node, :disconnect, [name])

    try do
      assert [] == :peer.call(remote, Node, :list, [])
      assert {:error, :unavailable} = call(remote, :status, [scope, id])
      assert {:error, :unavailable} = call(remote, :renew, [scope, id])
      assert {:error, :unavailable} = call(remote, :observe, [scope, id, nil])
      blocked = prepare(remote, loser)
      assert {:error, :preview_in_progress} = call(remote, :start, [loser, blocked])
      assert {:ok, %{run: current, media: :connected}} = call(owner, :status, [scope, id])
      assert current.run_id == renewed.run_id
      assert current.lease_until == renewed.lease_until
    after
      assert :peer.call(remote, Node, :connect, [name])
    end

    assert {:ok, %{run: recovered, media: :connected}} = call(remote, :status, [scope, id])
    assert recovered.run_id == renewed.run_id
    assert recovered.expires_at == renewed.expires_at
  end

  defp prepare(peer, scope) do
    {:ok, attempt} = call(peer, :prepare, [scope])
    attempt.id
  end

  defp await(peer, scope, id, media) do
    wait_until(
      fn -> call(peer, :status, [scope, id]) end,
      fn
        {:ok, %{media: ^media} = status} -> status
        _ -> nil
      end,
      System.monotonic_time(:millisecond) + 10_000
    )
  end

  defp call(peer, action, args),
    do: :peer.call(peer, FlowDialerNode, :call, [action, args], 15_000)
end
