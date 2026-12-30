defmodule Vxpipe.Console.Integration.FlowDialerDisconnectTest do
  use ExUnit.Case, async: false
  import Vxpipe.Console.Test.FlowDialer

  alias Vxpipe.CallEngine
  alias Vxpipe.Calls.Dialer.Control
  alias Vxpipe.Gateway.{Dialer, TestDialerPeer}

  @moduletag integration: true, capture_log: true

  setup do
    ctx = setup_editor() |> saved(menu())
    %{run: run} = ready(ctx)
    {client, channel, offer} = make_offer()
    {:ok, answer} = Dialer.offer(ctx.scope, run.id, offer, ctx.options)
    connect(client, channel, answer)
    %{run: run} = await(ctx, run.id, :connected)
    Map.merge(ctx, %{run: run, media: TestDialerPeer.connected(run)})
  end

  test "a crashed owner holds the slot until the previous WebRTC tree exits", ctx do
    %{run: run, media: media, scope: scope, options: opts} = ctx
    root_ref = Process.monitor(media.root)
    owner_ref = Process.monitor(media.owner)

    {:ok, room_ref} =
      CallEngine.monitor_room_completion(ctx.tenant, run.room_id, run.incarnation_id)

    stopping =
      TestDialerPeer.freeze(media.root, fn ->
        Process.exit(media.owner, :kill)
        assert_receive {:DOWN, ^owner_ref, :process, _, :killed}, 2_000
        assert_receive {:DOWN, ^room_ref, :process, _, _}, 3_000
        {:ok, stopped} = Control.withdraw(scope, run.id, :owner_lost, opts)
        recover(stopped, opts)
        refute_received {:DOWN, ^root_ref, :process, _, _}
        assert {:ok, %{state: :stopping}} = Control.fetch(scope, run.id, opts)
        {:ok, other} = Dialer.prepare(scope, opts)
        assert {:error, :preview_in_progress} = Dialer.start(scope, other.id, opts)
        stopped
      end)

    assert_receive {:DOWN, ^root_ref, :process, _, _}, 3_000
    recover(stopping, opts)
    assert %{run: %{reason: :owner_lost}} = await(ctx, run.id, :ended)
    %{run: fresh} = ready(ctx)
    refute fresh.run_id == run.run_id
    {:ok, _} = Dialer.stop(scope, fresh.id, :cancelled, opts)
    await(ctx, fresh.id, :ended)
  end

  for reason <- [:hangup, :owner_lost] do
    @reason reason
    test "#{reason} retires the WebRTC supervisor even when its ordinary messages stall", ctx do
      %{run: run, media: media, scope: scope, options: opts} = ctx
      root_ref = Process.monitor(media.root)
      peer_ref = Process.monitor(media.peer)

      TestDialerPeer.hold(media.root, fn ->
        case @reason do
          :owner_lost ->
            owner_ref = Process.monitor(media.owner)
            Process.exit(media.owner, :kill)
            assert_receive {:DOWN, ^owner_ref, :process, _, :killed}, 2_000
            assert {:error, :owner_lost} = Dialer.renew(scope, run.id, opts)

          :hangup ->
            assert {:ok, _} = Dialer.stop(scope, run.id, :hangup, opts)
        end

        assert_receive {:DOWN, ^root_ref, :process, _, :shutdown}, 3_000
        assert_receive {:DOWN, ^peer_ref, :process, _, _}, 1_000
        assert %{run: %{reason: @reason}} = await(ctx, run.id, :ended)
      end)
    end
  end

  test "recovery shuts down an unresponsive session when the owner dies", ctx do
    %{run: run, media: media, scope: scope, options: opts} = ctx
    session_ref = Process.monitor(media.session)
    owner_ref = Process.monitor(media.owner)
    root_ref = Process.monitor(media.root)

    TestDialerPeer.hold(media.session, fn ->
      Process.exit(media.owner, :kill)
      assert_receive {:DOWN, ^owner_ref, :process, _, :killed}, 2_000
      assert {:error, :owner_lost} = Dialer.renew(scope, run.id, opts)
      assert_receive {:DOWN, ^session_ref, :process, _, _}, 3_000
      assert_receive {:DOWN, ^root_ref, :process, _, _}, 3_000
      assert %{run: %{reason: :owner_lost}} = await(ctx, run.id, :ended)
    end)
  end

  defp recover(run, opts) do
    {:ok, task} = Dialer.recover(run, opts)
    ref = Process.monitor(task)
    assert_receive {:DOWN, ^ref, :process, ^task, reason}, 4_000
    assert reason in [:normal, :noproc]
  end
end
