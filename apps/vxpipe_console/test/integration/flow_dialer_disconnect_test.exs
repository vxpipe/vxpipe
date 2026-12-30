defmodule Vxpipe.Console.Integration.FlowDialerDisconnectTest do
  use ExUnit.Case, async: false
  import Vxpipe.Console.Test.FlowDialer

  alias Vxpipe.CallEngine
  alias Vxpipe.Calls.Dialer.Control
  alias Vxpipe.Gateway.{Dialer, TestDialerPeer}

  @moduletag integration: true, capture_log: true

  setup tags do
    if tags[:small_buffer] do
      original = Application.fetch_env!(:vxpipe_call_engine, CallEngine.Application)
      bounded = put_in(original, [:live_inspection, :maximum_retained_records], 4)
      Application.put_env(:vxpipe_call_engine, CallEngine.Application, bounded)

      on_exit(fn ->
        Application.put_env(:vxpipe_call_engine, CallEngine.Application, original)
      end)
    end

    setup_editor() |> saved(menu()) |> dial()
  end

  defp dial(ctx) do
    %{run: run} = ready(ctx)
    {client, channel, offer} = make_offer()
    {:ok, answer} = Dialer.offer(ctx.scope, run.id, offer, ctx.options)
    connect(client, channel, answer)
    %{run: run, activation_id: activation} = await(ctx, run.id, :connected)
    Map.merge(ctx, %{run: run, media: TestDialerPeer.connected(run), activation: activation})
  end

  test "an interruption blocks keys without changing caller, deadline or menu", ctx do
    %{run: run, media: media, scope: scope, options: opts, activation: menu} = ctx
    attempted = press(run, menu, 1, "1")
    TestDialerPeer.signal(media, :disconnected)
    assert %{activation_id: nil} = await(ctx, run.id, :interrupted)
    assert {:error, :not_connected} = Dialer.press(scope, run.id, attempted, opts)
    assert {:ok, renewed} = Dialer.renew(scope, run.id, opts)
    assert renewed.expires_at == run.expires_at
    TestDialerPeer.signal(media, :connected)
    assert %{activation_id: ^menu} = await(ctx, run.id, :connected)
    assert TestDialerPeer.connected(run) == media
    assert {:error, :not_connected} = Dialer.press(scope, run.id, attempted, opts)

    assert {:ok, %{status: :applied}} =
             Dialer.press(scope, run.id, press(run, menu, 2, "1"), opts)

    assert {:ok, _} = Dialer.stop(scope, run.id, :hangup, opts)
    await(ctx, run.id, :ended)
    assert {:ok, %{inspection: view}} = Dialer.observe(scope, run.id, nil, opts)
    assert Enum.count(view.history.facts, &(&1.kind == :keypad_pressed)) == 1
  end

  for event <- [:failed, :closed, :kill] do
    @event event
    test "a renewed caller ends on #{@event} without a stop request and cannot end a redial",
         ctx do
      %{run: run, media: media, scope: scope, options: opts} = ctx

      {:ok, room_ref} =
        CallEngine.monitor_room_completion(ctx.tenant, run.room_id, run.incarnation_id)

      root_ref = Process.monitor(media.root)
      assert {:ok, _} = Dialer.renew(scope, run.id, opts)
      lose_caller(media, @event)
      assert_receive {:DOWN, ^room_ref, :process, _, _}, 3_000
      assert_receive {:DOWN, ^root_ref, :process, _, _}, 2_000
      assert %{run: %{reason: :disconnected} = ended} = await(ctx, run.id, :ended)
      assert {:error, :lease_expired} = Dialer.renew(scope, run.id, opts)
      assert {:ok, ^ended} = Dialer.stop(scope, run.id, :hangup, opts)

      next = dial(ctx)
      refute next.run.run_id == run.run_id
      TestDialerPeer.replay(media, next.media, :failed)
      assert {:ok, %{media: :connected}} = Dialer.status(scope, next.run.id, opts)
      assert {:ok, _} = Dialer.stop(scope, next.run.id, :hangup, opts)
      assert %{run: %{reason: :hangup}} = await(next, next.run.id, :ended)
    end
  end

  defp lose_caller(media, :kill), do: Process.exit(media.peer, :kill)
  defp lose_caller(media, event), do: TestDialerPeer.signal(media, event)

  @tag small_buffer: true
  test "a lost observer during hangup preserves the last permitted result and its gaps", ctx do
    %{run: run, media: media, scope: scope, options: opts, activation: menu} = ctx

    for sequence <- 1..6 do
      assert {:ok, %{status: :ignored}} =
               Dialer.press(scope, run.id, press(run, menu, sequence, "#"), opts)
    end

    assert {:ok, %{inspection: last}} = Dialer.observe(scope, run.id, nil, opts)
    assert last.dropped > 0
    assert last.incomplete
    assert Enum.any?(last.history.facts, &(&1.kind == :keypad_pressed))
    buffer_ref = Process.monitor(media.buffer)
    Process.exit(media.buffer, :kill)
    assert_receive {:DOWN, ^buffer_ref, :process, _, :killed}, 1_000
    assert {:ok, _} = Dialer.renew(scope, run.id, opts)
    assert {:ok, %{media: :connected}} = Dialer.status(scope, run.id, opts)

    assert {:ok, %{status: :applied}} =
             Dialer.press(scope, run.id, press(run, menu, 7, "1"), opts)

    assert {:ok, _} = Dialer.stop(scope, run.id, :hangup, opts)
    await(ctx, run.id, :ended)
    assert {:ok, %{inspection: ended}} = Dialer.observe(scope, run.id, nil, opts)
    assert ended.incomplete
    assert ended.call.terminal_reason == :hangup
    assert ended.history == last.history
    assert ended.dropped == last.dropped
    assert ended.latest_fact_sequence == last.latest_fact_sequence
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
