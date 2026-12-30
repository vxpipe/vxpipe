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

    # Discard the first acknowledgement, then advance to a different outcome
    # before reconciling by command ID.
    _ = dispatch_dialer(ctx, :press, command)
    unmatched = Map.merge(req, press(run, menu, 2, "#"))
    ignored = %{"status" => "ignored", "reason" => "no_matching_action"}
    assert action(ctx, :press, unmatched) == ignored

    assert action(ctx, :key_status, Map.put(req, :command_id, command.command_id)) == %{
             "status" => "applied"
           }

    assert action(ctx, :press, command) == %{"status" => "applied"}
    assert action(ctx, :press, %{command | key: "9"}, 409)["error"]["code"] == "conflicting_key"
    repeat = Map.merge(req, press(run, menu, 3, "1"))
    assert action(ctx, :press, repeat) == %{"status" => "applied"}
    assert action(ctx, :key_status, Map.put(req, :command_id, unmatched.command_id)) == ignored

    assert %{"media_confirmed" => true, "reason" => "hangup"} =
             action(ctx, :stop, Map.put(req, :reason, "hangup"))

    await(ctx, id, :ended)
    assert %{"media_confirmed" => true, "state" => "ended"} = action(ctx, :status, req)
    result = action(ctx, :observe, Map.put(req, :cursor, nil))
    assert result["revision"] > 0
    # Setting an already-true flag succeeds without another variable revision.
    assert result["latest_variable_revision"] == 1
    assert result["latest_fact_sequence"] > 0
    assert result["run_id"] == run_id
    assert result["snapshot"]["call"]["state"] == "ended"
    assert result["snapshot"]["variables"]["value"]["sections"]["order"]["value"]["callback"]
    presses = for %{"value" => %{"keypad" => info}} <- result["snapshot"]["timeline"], do: info
    assert [first, %{"key" => "#", "outcome" => ^ignored}, second] = presses
    refute first["event_id"] == second["event_id"]

    for entry <- [first, second] do
      assert %{"key" => "1", "outcome" => %{"status" => "applied"}} = entry
    end

    assert result["snapshot"]["completeness"]["state"] == "complete"
    encoded = JSON.encode!(result)

    for private <- [ctx.tab, ctx.token, "source_digest", "session_id", "credential", "join_token"] do
      refute encoded =~ private
    end
  end

  for key <- ["1", "6"] do
    @key key
    test "an Entry press delayed after the Gateway attachment check cannot use the next menu for #{key}",
         setup do
      source =
        put_in(menu(), [:participants, "__entry__"], %{
          type: "entry",
          wait_for_key_ms: 30_000,
          on_no_key: "handoff",
          keypad_actions: %{caller: %{@key => %{type: "transfer", participant: "billing"}}}
        })

      ctx = saved(setup, Map.put(source, :name, "Race menu"))
      gate = :atomics.new(1, [])

      options =
        Keyword.merge(ctx.options,
          dialer_authority: {__MODULE__, {self(), gate}},
          dialer_check_ms: 30_000
        )

      %{run: run} = ready(%{ctx | options: options})
      {client, channel, offer} = make_offer()
      {:ok, answer} = Dialer.offer(ctx.scope, run.id, offer, ctx.options)
      join_caller(client, channel, answer)

      menu =
        wait_until(
          fn -> Dialer.status(ctx.scope, run.id, ctx.options) end,
          fn
            {:ok, %{media: :connected, activation_id: id}}
            when is_binary(id) and id != "waiting" ->
              id

            _ ->
              nil
          end,
          System.monotonic_time(:millisecond) + 2_000
        )

      refute_received {:ex_webrtc, ^client, {:data, ^channel, _}}
      digit = press(run, menu, 1, @key)
      :atomics.put(gate, 1, 1)
      delayed = Task.async(fn -> Dialer.press(ctx.scope, run.id, digit, ctx.options) end)
      assert_receive {:revalidating, owner, ref}, 1_000

      try do
        Vxpipe.CallEngine.TestCallStartup.expire_entry_menu(ctx.tenant, run.room_id, menu)
        assert_receive {:ex_webrtc, ^client, {:data, ^channel, payload}}, 4_000
        assert %{"id" => "setup-ready", "type" => "bot-ready"} = JSON.decode!(payload)
      after
        send(owner, {:resume, ref})
      end

      assert {:ok, %{status: :ignored, reason: "stale_activation"}} = Task.await(delayed)
      %{activation_id: next} = await(ctx, run.id, :connected)
      refute next == menu
      {:ok, %{inspection: before}} = Dialer.observe(ctx.scope, run.id, nil, ctx.options)
      assert before.call.latest_variable_revision == 0
      command = press(run, next, 2, "1")
      assert {:ok, %{status: :applied}} = Dialer.press(ctx.scope, run.id, command, ctx.options)

      assert {:ok, %{status: :ignored, reason: "stale_activation"}} =
               Dialer.key_status(ctx.scope, run.id, digit.command_id, ctx.options)

      {:ok, _} = Dialer.stop(ctx.scope, run.id, :hangup, ctx.options)
      await(ctx, run.id, :ended)
      {:ok, %{inspection: final}} = Dialer.observe(ctx.scope, run.id, nil, ctx.options)
      facts = final.history.facts

      transfers =
        for %{kind: :participant_transfer_started, payload: details} <- facts, do: details

      assert [%{"trigger" => %{"type" => "entry"}, "destination_flow_key" => "agent"}] = transfers
      presses = for %{kind: :keypad_pressed, payload: details} <- facts, do: details

      assert [
               %{"key" => @key, "outcome" => "ignored", "reason" => "stale_activation"},
               %{"key" => "1", "outcome" => "applied"}
             ] = presses

      assert final.call.latest_variable_revision == 1
      section = final.history.variable_snapshots.latest.sections["order"]
      assert section.value["callback"] == true
      refute section.value["billing"]
    end
  end

  # Only the supervised owner has this adapter. Pause its final authorization
  # read after the attachment check while Entry advances independently.
  def current({observer, gate}, scope) do
    if :atomics.compare_exchange(gate, 1, 1, 0) == :ok do
      ref = make_ref()
      send(observer, {:revalidating, self(), ref})

      receive do
        {:resume, ^ref} -> :ok
      after
        5_000 -> raise "menu handoff timed out"
      end
    end

    Vxpipe.Persistence.Dialer.Authority.current(Repo, scope)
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
end
