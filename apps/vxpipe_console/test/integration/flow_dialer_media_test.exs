defmodule Vxpipe.Console.Integration.FlowDialerMediaTest do
  use ExUnit.Case, async: false
  import Vxpipe.Console.Test.FlowDialer

  alias ExWebRTC.{PeerConnection, SessionDescription}
  alias Vxpipe.Calls.PublicId
  alias Vxpipe.Gateway.Dialer
  alias Vxpipe.Persistence.{Dialer.Store, Repo}
  @moduletag integration: true, capture_log: true

  setup do
    setup_editor() |> saved(menu())
  end

  test "the exact browser can negotiate once, update a variable and transfer with ordered receipts",
       ctx do
    %{scope: scope, options: opts} = ctx
    %{run: run} = ready(ctx)
    id = run.id
    {client, channel, offer} = make_offer()
    other = %{scope | editor_digest: :crypto.strong_rand_bytes(32)}
    assert {:error, :not_found} = Dialer.offer(other, id, offer, opts)
    early = press(run, "waiting", 1, "1")
    assert {:error, :not_connected} = Dialer.press(scope, id, early, opts)
    assert {:ok, answer} = Dialer.offer(scope, id, offer, opts)
    assert {:error, :already_claimed} = Dialer.offer(scope, id, offer, opts)
    assert {:error, :not_connected} = Dialer.press(scope, id, press(run, "waiting", 2, "1"), opts)
    connect(client, channel, answer)
    %{activation_id: activation} = await(ctx, id, :connected)
    assert is_binary(activation)
    refute activation == "waiting"
    assert {:error, :not_connected} = Dialer.press(scope, id, early, opts)
    assert {:error, :not_found} = Dialer.press(other, id, press(run, activation, 3, "1"), opts)
    command = press(run, activation, 3, "1")
    assert {:ok, %{status: :applied}} = Dialer.press(scope, id, command, opts)
    assert {:ok, %{status: :applied}} = Dialer.press(scope, id, command, opts)
    assert {:error, :conflicting_key} = Dialer.press(scope, id, %{command | key: "6"}, opts)
    assert {:error, :old_sequence} = Dialer.press(scope, id, press(run, activation, 2, "1"), opts)

    assert {:ok, %{status: :ignored, reason: "no_matching_action"}} =
             Dialer.press(scope, id, press(run, activation, 4, "#"), opts)

    transfer = press(run, activation, 5, "6")
    assert {:ok, %{status: :pending}} = Dialer.press(scope, id, transfer, opts)
    assert {:ok, %{status: :applied}} = Dialer.key_status(scope, id, command.command_id, opts)
    assert {:error, :not_found} = Dialer.key_status(other, id, transfer.command_id, opts)
    assert %{status: :applied} = settled(ctx, id, transfer)
    assert {:ok, %{activation_id: next}} = Dialer.status(scope, id, opts)
    refute activation == next

    assert {:ok, %{status: :ignored, reason: "stale_activation"}} =
             Dialer.press(scope, id, press(run, activation, 6, "1"), opts)

    assert {:ok, %{status: :applied}} = Dialer.press(scope, id, press(run, next, 7, "1"), opts)
    assert {:ok, observation} = Dialer.observe(scope, id, nil, opts)
    panel = Vxpipe.Console.FlowDialerJSON.render(observation).snapshot

    assert Enum.count(panel["timeline"], fn item ->
             get_in(item, ["value", "keypad", "outcome"]) == %{
               "status" => "ignored",
               "reason" => "stale_activation"
             }
           end) == 1

    assert {:ok, _} = Dialer.stop(scope, id, :hangup, opts)
    assert %{run: %{reason: :hangup}} = await(ctx, id, :ended)
    assert {:ok, %{status: :applied}} = Dialer.press(scope, id, transfer, opts)
    assert {:error, :not_connected} = Dialer.press(scope, id, press(run, next, 8, "6"), opts)
    assert {:ok, %{status: :applied}} = Dialer.key_status(scope, id, command.command_id, opts)
    refute_received {:ex_webrtc, ^client, {:data, ^channel, _}}
  end

  test "the private observer sees variable updates and a consistent result after room teardown",
       ctx do
    %{scope: scope, options: opts} = ctx
    %{run: run} = ready(ctx)
    id = run.id
    {client, channel, offer} = make_offer()
    {:ok, answer} = Dialer.offer(scope, id, offer, opts)
    connect(client, channel, answer)
    %{activation_id: activation} = await(ctx, id, :connected)
    other = %{scope | editor_digest: :crypto.strong_rand_bytes(32)}
    assert {:error, :not_found} = Dialer.observe(other, id, nil, opts)
    assert {:error, :not_found} = Dialer.discard(other, id, opts)
    assert {:error, :in_progress} = Dialer.discard(scope, id, opts)
    assert {:ok, %{cursor: cursor, inspection: first}} = Dialer.observe(scope, id, nil, opts)
    assert first.call.id == run.run_id
    assert first.call.state == :running
    assert first.call.latest_variable_revision == 0
    assert first.latest_fact_sequence > 0

    assert {:error, :call_not_live} =
             Vxpipe.CallEngine.LiveInspection.Buffer.snapshot(ctx.tenant, run.run_id)

    watch = Task.async(fn -> Dialer.observe(scope, id, cursor, opts) end)
    key = press(run, activation, 1, "1")
    assert {:ok, %{status: :applied}} = Dialer.press(scope, id, key, opts)
    assert {:ok, %{cursor: changed, inspection: updated}} = Task.await(watch, 3_000)
    assert changed > cursor
    assert updated.revision > first.revision

    latest =
      wait_until(
        fn -> Dialer.observe(scope, id, nil, opts) end,
        fn
          {:ok, %{inspection: %{call: %{latest_variable_revision: 1}} = inspection}} -> inspection
          _ -> nil
        end,
        System.monotonic_time(:millisecond) + 3_000
      )

    assert latest.history.variable_snapshots.latest.source == :dtmf
    assert latest.history.variable_snapshots.latest.sections["order"].value["callback"] == true
    assert {:ok, _} = Dialer.stop(scope, id, :hangup, opts)
    await(ctx, id, :ended)
    assert {:ok, %{inspection: result}} = Dialer.observe(scope, id, cursor, opts)
    assert result.call.state == :ended
    assert result.call.terminal_reason == :hangup
    assert result.revision > latest.revision
    assert result.latest_fact_sequence >= latest.latest_fact_sequence
    refute result.incomplete
    assert Enum.count(result.history.facts, &(&1.kind == :keypad_pressed)) == 1
    assert result.history.variable_snapshots.latest == latest.history.variable_snapshots.latest
    assert {:ok, %{inspection: same}} = Dialer.observe(scope, id, nil, opts)
    assert result.history == same.history
    assert :ok = Dialer.discard(scope, id, opts)
    assert {:error, :not_found} = Dialer.observe(scope, id, nil, opts)
    assert :ok = Dialer.discard(scope, id, opts)
    assert {:ok, %{state: :ended}} = Store.fetch(Repo, scope, id, &DateTime.utc_now/0)
  end

  test "redial retires the prior result on connection even without a browser discard", ctx do
    %{scope: scope, options: opts} = ctx
    %{run: first} = ready(ctx)
    {client, channel, offer} = make_offer()
    {:ok, answer} = Dialer.offer(scope, first.id, offer, opts)
    connect(client, channel, answer)
    await(ctx, first.id, :connected)
    assert {:ok, _} = Dialer.stop(scope, first.id, :hangup, opts)
    await(ctx, first.id, :ended)
    %{run: cancelled} = ready(ctx)
    {client, channel, offer} = make_offer(:recvonly)
    {:ok, answer} = Dialer.offer(scope, cancelled.id, offer, opts)
    assert :ok = PeerConnection.set_remote_description(client, answer)
    assert_receive {:ex_webrtc, ^client, {:data_channel_state_change, ^channel, :open}}, 5_000

    assert {:ok, %{media: :connecting, activation_id: nil}} =
             Dialer.status(scope, cancelled.id, opts)

    assert {:ok, _} = Dialer.stop(scope, cancelled.id, :cancelled, opts)
    await(ctx, cancelled.id, :ended)
    %{run: second} = ready(ctx)
    assert {:ok, _} = Dialer.observe(scope, first.id, nil, opts)
    {client, channel, offer} = make_offer()
    {:ok, answer} = Dialer.offer(scope, second.id, offer, opts)
    connect(client, channel, answer)
    await(ctx, second.id, :connected)
    assert {:error, :not_found} = Dialer.observe(scope, first.id, nil, opts)
    assert {:ok, _} = Dialer.observe(scope, second.id, nil, opts)
    assert {:ok, _} = Dialer.stop(scope, second.id, :hangup, opts)
    await(ctx, second.id, :ended)
  end

  test "the session-only HTTP boundary carries one private peer, ordered keys and the result",
       ctx do
    import Vxpipe.Console.Test.FlowDialerHTTP
    ctx = mounted(ctx)
    %{"request_id" => id} = action(ctx, :prepare)
    req = %{request_id: id}
    assert %{"run_id" => run_id} = action(ctx, :start, req)
    assert {:ok, run} = Store.fetch(Repo, ctx.scope, id, &DateTime.utc_now/0)
    track(run)
    await(ctx, id, :awaiting_offer)
    {client, channel, offer} = make_offer()
    response = action(ctx, :offer, Map.put(req, :sdp, offer.sdp))
    assert %{"sdp" => sdp, "type" => "answer"} = response
    assert map_size(response) == 2
    connect(client, channel, %SessionDescription{type: :answer, sdp: sdp})
    await(ctx, id, :connected)

    assert %{"activation_id" => menu, "media" => "connected", "run_id" => ^run_id} =
             action(ctx, :status, req)

    command = Map.merge(req, press(run, menu, 1, "1"))

    assert action(ctx, :press, Map.put(command, :caller, "other"), 400)["error"]["code"] ==
             "invalid_request"

    assert action(%{ctx | tab: PublicId.uuid()}, :press, command, 404)["error"]["code"] ==
             "not_found"

    assert action(ctx, :press, command) == %{"status" => "applied"}
    assert action(ctx, :press, command) == %{"status" => "applied"}

    assert action(ctx, :key_status, Map.put(req, :command_id, command.command_id)) == %{
             "status" => "applied"
           }

    assert action(ctx, :press, %{command | key: "9"}, 409)["error"]["code"] == "conflicting_key"

    assert %{"media_confirmed" => true, "reason" => "hangup"} =
             action(ctx, :stop, Map.put(req, :reason, "hangup"))

    await(ctx, id, :ended)
    assert %{"media_confirmed" => true, "state" => "ended"} = action(ctx, :status, req)
    result = action(ctx, :observe, Map.put(req, :cursor, nil))
    assert result["revision"] > 0
    assert result["latest_variable_revision"] == 1
    assert result["latest_fact_sequence"] > 0
    assert result["run_id"] == run_id
    assert result["snapshot"]["call"]["state"] == "ended"
    assert result["snapshot"]["variables"]["value"]["sections"]["order"]["value"]["callback"]
    assert Enum.count(result["snapshot"]["timeline"], & &1["value"]["keypad"]) == 1
    assert result["snapshot"]["completeness"]["state"] == "complete"
    encoded = JSON.encode!(result)

    for private <- [ctx.tab, ctx.token, "source_digest", "session_id", "credential", "join_token"] do
      refute encoded =~ private
    end
  end

  test "a committed hangup while checking the menu prevents first delivery", ctx do
    %{run: run} = ready(ctx)
    {client, channel, offer} = make_offer()
    {:ok, answer} = Dialer.offer(ctx.scope, run.id, offer, ctx.options)
    connect(client, channel, answer)
    %{activation_id: menu} = await(ctx, run.id, :connected)
    command = press(run, menu, 1, "1")

    task =
      Vxpipe.CallEngine.TestCallStartup.hold_room(ctx.tenant, run.room_id, fn ->
        task = Task.async(fn -> Dialer.press(ctx.scope, run.id, command, ctx.options) end)
        Vxpipe.CallEngine.TestCallStartup.await_pending_activation(ctx.tenant, run.room_id)
        assert {:ok, %{state: :stopping}} = Dialer.stop(ctx.scope, run.id, :hangup, ctx.options)
        task
      end)

    assert {:error, :not_connected} = Task.await(task)
    assert %{run: %{reason: :hangup}} = await(ctx, run.id, :ended)
    assert {:error, :not_connected} = Dialer.press(ctx.scope, run.id, command, ctx.options)
  end

  test "confirmed remote loss ends a healthy room without a Console hangup", ctx do
    %{run: run} = ready(ctx)
    {client, channel, offer} = make_offer()
    {:ok, answer} = Dialer.offer(ctx.scope, run.id, offer, ctx.options)
    connect(client, channel, answer)
    await(ctx, run.id, :connected)
    assert {:ok, _} = Dialer.renew(ctx.scope, run.id, ctx.options)
    :ok = PeerConnection.close(client)
    assert %{run: %{reason: :disconnected}} = await(ctx, run.id, :ended, 19_000)
    assert {:ok, %{state: :ended}} = Store.fetch(Repo, ctx.scope, run.id, &DateTime.utc_now/0)
  end

  test "a failed one-use negotiation closes the room and cannot be rejoined", ctx do
    %{run: run} = ready(ctx)
    invalid = %SessionDescription{type: :offer, sdp: "invalid"}
    assert {:error, :media_failed} = Dialer.offer(ctx.scope, run.id, invalid, ctx.options)
    assert %{run: %{reason: :media_failed}} = await(ctx, run.id, :ended)
    assert {:error, :not_connected} = Dialer.offer(ctx.scope, run.id, invalid, ctx.options)
  end

  defp settled(ctx, id, command) do
    wait_until(
      fn -> Dialer.key_status(ctx.scope, id, command.command_id, ctx.options) end,
      fn
        {:ok, %{status: status} = response} when status != :pending -> response
        _ -> nil
      end,
      System.monotonic_time(:millisecond) + 8_000
    )
  end

  defp press(run, activation, n, key),
    do: %{
      run_id: run.run_id,
      command_id: "#{n}." <> PublicId.uuid(),
      activation_id: activation,
      sequence: n,
      key: key
    }

  defp menu do
    schema = %{
      "type" => "object",
      "properties" => %{
        "callback" => %{"type" => "boolean"},
        "billing" => %{"type" => "boolean"}
      },
      "additionalProperties" => false
    }

    source = source()
    receiver = source.participants["agent"]
    permissions = %{"order" => ["read", "write"]}
    key = fn path -> %{type: "variable", section: "order", path: [path]} end

    agent =
      Map.merge(receiver, %{
        variable_permissions: permissions,
        transfers: ["billing"],
        keypad_actions: %{
          caller: %{"1" => key.("callback"), "6" => %{type: "transfer", participant: "billing"}}
        }
      })

    billing =
      Map.merge(receiver, %{
        description: "Billing",
        prompt: "Help with billing.",
        variable_permissions: permissions,
        keypad_actions: %{caller: %{"1" => key.("billing")}}
      })

    source
    |> Map.put(:call_variables, %{sections: %{"order" => %{schema: schema}}})
    |> put_in([:participants, "agent"], agent)
    |> put_in([:participants, "billing"], billing)
  end
end
