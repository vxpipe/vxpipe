defmodule Vxpipe.Console.Integration.FlowDialerMediaTest do
  use ExUnit.Case, async: false
  import Vxpipe.Console.Test.FlowDialer

  alias ExWebRTC.{MediaStreamTrack, PeerConnection, SessionDescription}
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
    assert {:ok, _} = Dialer.stop(scope, id, :hangup, opts)
    assert %{run: %{reason: :hangup}} = await(ctx, id, :ended)
    assert {:ok, %{status: :applied}} = Dialer.press(scope, id, transfer, opts)
    assert {:error, :not_connected} = Dialer.press(scope, id, press(run, next, 8, "6"), opts)
    assert {:ok, %{status: :applied}} = Dialer.key_status(scope, id, command.command_id, opts)
    refute_received {:ex_webrtc, ^client, {:data, ^channel, _}}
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

  defp make_offer do
    client = start_supervised!({PeerConnection, [ice_servers: []]})
    :ok = PeerConnection.controlling_process(client, self())
    {:ok, channel} = PeerConnection.create_data_channel(client, "chat", ordered: true)

    {:ok, _} =
      PeerConnection.add_transceiver(client, MediaStreamTrack.new(:audio), direction: :sendrecv)

    {:ok, offer} = PeerConnection.create_offer(client)
    :ok = PeerConnection.set_local_description(client, offer)
    assert_receive {:ex_webrtc, ^client, {:ice_gathering_state_change, :complete}}, 5_000
    {client, channel.ref, PeerConnection.get_local_description(client)}
  end

  defp connect(client, channel, answer) do
    :ok = PeerConnection.set_remote_description(client, answer)
    assert_receive {:ex_webrtc, ^client, {:data_channel_state_change, ^channel, :open}}, 5_000

    :ok =
      PeerConnection.send_data(
        client,
        channel,
        JSON.encode!(%{
          id: "setup-ready",
          label: "rtvi-ai",
          type: "client-ready",
          data: %{version: "2.1.0"}
        })
      )

    assert_receive {:ex_webrtc, ^client, {:data, ^channel, payload}}, 8_000
    assert %{"id" => "setup-ready", "type" => "bot-ready"} = JSON.decode!(payload)
  end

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
