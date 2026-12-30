defmodule Vxpipe.Console.Integration.FlowDialerExpiryTest do
  use ExUnit.Case, async: false
  import Ecto.Query, only: [from: 2]
  import Vxpipe.Console.Test.FlowDialer
  import Vxpipe.Console.Test.FlowDialerPhone
  alias Vxpipe.CallEngine
  alias Vxpipe.Calls.Dialer.Sweeper
  alias Vxpipe.Console.Test.FlowDialerClock
  alias Vxpipe.Gateway.Dialer
  alias Vxpipe.Gateway.Telephony.{LegSupervisor, MediaSupervisor, OutgoingLeg}
  alias Vxpipe.Persistence.{Dialer.Store, Repo}
  alias Vxpipe.Persistence.Schema.{Call, DialerRun, DialerTransfer, DialerObservation}

  @moduletag :integration
  @moduletag capture_log: true, timeout: 75_000
  @left 46
  @event [:vxpipe, :dialer, :unconfirmed_termination]

  setup do
    ctx = configure(setup_editor(), carrier_mode: "blocked-end")
    engine = Application.fetch_env!(:vxpipe_call_engine, CallEngine.Application)
    # Leave the phone ringing through expiry even if the carrier ignores its time limit.
    Application.put_env(
      :vxpipe_call_engine,
      CallEngine.Application,
      put_in(engine, [:call_lifecycle, :readiness_timeout_ms], 65_000)
    )

    on_exit(fn -> Application.put_env(:vxpipe_call_engine, CallEngine.Application, engine) end)

    start_supervised!(
      {Sweeper, [repository: {Store, Repo}, recover: &Dialer.recover(&1, ctx.options)]}
    )

    id = make_ref()
    :ok = :telemetry.attach(id, @event, &__MODULE__.report/4, self())
    on_exit(fn -> :telemetry.detach(id) end)
    source = put_in(direct(), [:participants, "desk", :connection, :ring_timeout_ms], 60_000)
    ctx = saved(ctx, Map.put(source, :limits, %{max_duration_ms: 86_400_000}))

    %{
      ctx
      | options: Keyword.put(ctx.options, :dialer_repository, {FlowDialerClock, {Repo, @left}})
    }
  end

  def report(@event, counts, metadata, receiver),
    do: send(receiver, {:unconfirmed, counts, metadata})

  for mode <- [:ringing, :bridged] do
    @mode mode
    test "an unresponsive #{@mode} carrier cannot hold a room or keep its private data", ctx do
      %{run: run, dial: dial, leg: leg} = call = dial(ctx)
      assert run.draft.max_duration_ms == 86_400_000
      assert DateTime.diff(run.expires_at, run.created_at, :microsecond) == 3_600_000_000
      assert dial.limits.answered + dial.limits.ring + 5 < @left
      assert Repo.get!(DialerTransfer, dial.leg_id).run_id == run.run_id
      [{owner, _}] = Registry.lookup(Dialer.Registry, run.run_id)
      owner_ref = Process.monitor(owner)
      leg_ref = Process.monitor(leg)

      {:ok, room_ref} =
        CallEngine.monitor_room_completion(ctx.tenant, run.room_id, run.incarnation_id)

      bridge = monitor_bridge(ctx, call, @mode)
      assert {:ok, _} = Dialer.renew(ctx.scope, run.id, ctx.options)

      until_check = DateTime.diff(run.expires_at, DateTime.utc_now(), :millisecond) - 2_000
      assert until_check > 0
      refute_receive {:test_telephony_end_leg, _}, until_check
      assert {:ok, renewed} = Dialer.renew(ctx.scope, run.id, ctx.options)
      assert renewed.lease_until == run.expires_at

      assert {:ok, %{media: :connected, run: %{state: :active}}} =
               Dialer.status(ctx.scope, run.id, ctx.options)

      assert {:ok, _} = Dialer.observe(ctx.scope, run.id, nil, ctx.options)
      assert {:ok, ^leg} = LegSupervisor.lookup_outgoing(dial.leg_id)

      assert Repo.exists?(
               from(o in DialerObservation,
                 where: o.call_id == ^run.run_id and o.capability == :telephony
               )
             )

      assert_receive {:test_telephony_end_leg, request}, 5_000
      assert not DateTime.before?(DateTime.utc_now(), run.expires_at)
      assert request.leg.leg_id == dial.leg_id
      assert_receive {:test_telephony_end_pending, command}, 1_000
      command_ref = Process.monitor(command)
      assert_receive {:unconfirmed, %{count: 1}, metadata}, 1_000
      assert metadata == %{}
      assert_receive {:DOWN, ^leg_ref, :process, ^leg, _}, 1_000
      assert_receive {:DOWN, ^room_ref, :process, _, _}, 2_000
      assert_receive {:DOWN, ^owner_ref, :process, ^owner, _}, 1_000
      assert_unbridged(bridge)
      assert {:error, :media_session_not_found} = MediaSupervisor.snapshot(dial.leg_id)
      assert {:error, :not_found} = Dialer.status(ctx.scope, run.id, ctx.options)
      assert {:error, :not_found} = Dialer.observe(ctx.scope, run.id, nil, ctx.options)

      wait_until(
        fn -> Repo.get(DialerRun, run.id) end,
        fn
          nil -> :gone
          _ -> nil
        end,
        System.monotonic_time(:millisecond) + 2_000
      )

      refute Repo.exists?(DialerTransfer)
      refute Repo.exists?(DialerObservation)
      refute Repo.exists?(Call)
      assert {:error, :not_found} = Dialer.start(ctx.scope, run.id, ctx.options)
      assert_receive {:DOWN, ^command_ref, :process, ^command, _}, 2_000
      refute_received {:test_telephony_end_leg, _}
      refute_received {:unconfirmed, _, _}
      %{run: next} = ready(ctx)
      refute run.run_id == next.run_id
      {:ok, _} = Dialer.stop(ctx.scope, next.id, :hangup, ctx.options)
      await(ctx, next.id, :ended)
      refute_received {:test_telephony_dial, _}
    end
  end

  defp assert_unbridged(nil), do: :ok
  defp assert_unbridged(bridge), do: assert_receive({:DOWN, ^bridge, :process, _, _}, 1_000)

  defp monitor_bridge(_, _, :ringing), do: nil

  defp monitor_bridge(
         ctx,
         %{leg: leg, dial: dial, run: run, client: client, channel: channel},
         :bridged
       ) do
    assert :ok = OutgoingLeg.dispatch(leg, event(:answered), 2_000)
    open_phone(ctx, run, dial)
    assert_receive {:ex_webrtc, ^client, {:data, ^channel, payload}}, 8_000
    assert %{"id" => "setup-ready", "type" => "bot-ready"} = JSON.decode!(payload)

    assert {:ok, %{connection: connection, attachment: %{admission: :main}}} =
             MediaSupervisor.snapshot(dial.leg_id)

    Process.monitor(connection)
  end
end
