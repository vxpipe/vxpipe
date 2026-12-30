defmodule Vxpipe.Console.Integration.FlowDialerPhoneTest do
  use ExUnit.Case, async: false
  import Vxpipe.Console.Test.FlowDialer
  import Vxpipe.Console.Test.FlowDialerPhone

  alias Vxpipe.Gateway.Dialer
  alias Vxpipe.Gateway.Telephony.{MediaAdmission, MediaSupervisor, OutgoingLeg}
  alias Vxpipe.Persistence.Repo
  alias Vxpipe.Persistence.Schema.{Call, DialerTransfer}

  @moduletag :integration
  @moduletag capture_log: true
  @sound "https://example.invalid/dialer-phone.wav"

  setup tags do
    ctx = configure(setup_editor(), fail?: Map.get(tags, :fail?, false))
    saved(ctx, phone_source(Map.get(tags, :route, :direct)))
  end

  test "a cold URL waits for admission and a direct phone call waits for usable caller media",
       ctx do
    {:ok, pending} = Dialer.prepare(ctx.scope, ctx.options)
    {:ok, _} = Dialer.stop(ctx.scope, pending.id, :cancelled, ctx.options)
    refute_received {:test_opening_audio_fetch, _, _}
    refute_received {:test_telephony_dial, _}

    %{run: run} = ready(ctx)
    assert_received {:test_opening_audio_fetch, @sound, _}
    refute_received {:test_opening_audio_fetch, _, _}
    refute_received {:test_telephony_dial, _}
    {client, channel, offer} = make_offer()
    {:ok, answer} = Dialer.offer(ctx.scope, run.id, offer, ctx.options)
    refute_received {:test_telephony_dial, _}
    join_caller(client, channel, answer)
    await(ctx, run.id, :connected)
    {dial, _leg} = ringing()
    assert dial.from == "+15550001000"
    assert dial.to == "+15550001001"
    assert dial.limits.answered < 3600
    assert Repo.get!(DialerTransfer, dial.leg_id).run_id == run.run_id
    refute Repo.exists?(Call)
    {:ok, _} = Dialer.stop(ctx.scope, run.id, :hangup, ctx.options)
    assert_receive {:test_telephony_end_leg, end_leg}, 2_000
    assert end_leg.leg.leg_id == dial.leg_id
    await(ctx, run.id, :ended)
    assert_revoked(ctx, dial)
    refute_received {:test_telephony_dial, _}
    refute_received {:test_telephony_answer, _}
    refute Repo.exists?(Call)
  end

  test "a stalled leg cannot keep its media reservation when the dialer allows redial", ctx do
    %{run: run, dial: dial, leg: leg} = dial(ctx)
    :ok = :sys.suspend(leg)

    try do
      {:ok, _} = Dialer.stop(ctx.scope, run.id, :hangup, ctx.options)
      await(ctx, run.id, :ended, 6_000)
      assert_revoked(ctx, dial)
    after
      :ok = :sys.resume(leg)
    end

    assert_receive {:test_telephony_end_leg, end_leg}, 2_000
    assert end_leg.leg.leg_id == dial.leg_id
    refute_received {:test_telephony_dial, _}
  end

  defp assert_revoked(ctx, dial) do
    token = dial.media_url |> URI.parse() |> Map.fetch!(:path) |> Path.basename()

    result =
      MediaAdmission.consume(ctx.options[:media_admission], ctx.phone_service.ingress_key, token)

    revoked = match?({:error, :invalid_media_token}, result)
    assert revoked, "a previous staff media reservation was usable after the slot was released"
  end

  @tag fail?: true
  test "a failed download frees the slot without opening a room or dialing", ctx do
    {:ok, pending} = Dialer.prepare(ctx.scope, ctx.options)
    refute_received {:test_opening_audio_fetch, _, _}
    {:ok, run} = Dialer.start(ctx.scope, pending.id, ctx.options)
    track(run)
    assert_receive {:test_opening_audio_fetch, @sound, _}, 2_000
    assert %{run: %{room_id: nil, reason: :failed}} = await(ctx, run.id, :ended)
    {:ok, again} = Dialer.prepare(ctx.scope, ctx.options)
    assert {:ok, another} = Dialer.start(ctx.scope, again.id, ctx.options)
    track(another)
    await(ctx, another.id, :ended)
    refute_received {:test_telephony_dial, _}
  end

  for route <- [:direct, :menu, :opening] do
    @tag route: route, timeout: 55_000
    test "staff never rings through a withheld WebRTC answer for #{route}", ctx do
      timeout =
        :vxpipe_call_engine
        |> Application.fetch_env!(Vxpipe.CallEngine.Application)
        |> Keyword.fetch!(:call_lifecycle)
        |> Keyword.fetch!(:readiness_timeout_ms)

      earliest_timeout = System.monotonic_time(:millisecond) + timeout
      %{run: run} = ready(ctx)
      {_client, _channel, offer} = make_offer()
      {:ok, _answer} = Dialer.offer(ctx.scope, run.id, offer, ctx.options)

      assert {:ok, ref} =
               Vxpipe.CallEngine.monitor_room_completion(
                 ctx.tenant,
                 run.room_id,
                 run.incarnation_id
               )

      assert_receive {:DOWN, ^ref, :process, _, _}, timeout + 8_000
      assert System.monotonic_time(:millisecond) >= earliest_timeout
      %{run: ended} = await(ctx, run.id, :ended)
      refute ended.media_confirmed
      assert ended.reason in [:connection_timeout, :disconnected, :media_failed]
      refute_received {:test_telephony_dial, _}
      refute Repo.exists?(DialerTransfer)
    end
  end

  for route <- [:menu, :opening] do
    @tag route: route
    test "Entry dials the configured phone once after no key on #{route}", ctx do
      %{run: run} = begin_call(ctx)

      wait_until(
        fn -> Dialer.status(ctx.scope, run.id, ctx.options) end,
        fn
          {:ok, %{activation_id: "opening:" <> _}} -> nil
          {:ok, %{activation_id: id}} when is_binary(id) and id != "waiting" -> id
          _ -> nil
        end,
        System.monotonic_time(:millisecond) + 3_000
      )

      refute_received {:test_telephony_dial, _}
      {dial, _} = ringing()
      assert dial.to == "+15550001001"
      {:ok, _} = Dialer.stop(ctx.scope, run.id, :hangup, ctx.options)
      await(ctx, run.id, :ended)
      assert_receive {:test_telephony_end_leg, end_leg}, 2_000
      assert end_leg.leg.leg_id == dial.leg_id
      refute_received {:test_telephony_dial, _}
    end
  end

  @tag route: :backup
  test "a confirmed busy primary rings only the configured backup", ctx do
    %{run: run, dial: first, leg: leg} = dial(ctx)
    assert first.to == "+15550001001"
    assert :ok = OutgoingLeg.dispatch(leg, event(:ended, end_reason: :busy), 2_000)
    {second, _} = ringing()
    assert first.leg_id != second.leg_id
    assert second.to == "+15550001002"
    assert second.from == first.from
    assert Repo.get!(DialerTransfer, second.leg_id).run_id == run.run_id
    {:ok, _} = Dialer.stop(ctx.scope, run.id, :hangup, ctx.options)
    await(ctx, run.id, :ended)
    assert_receive {:test_telephony_end_leg, end_leg}, 2_000
    assert end_leg.leg.leg_id == second.leg_id
    refute_received {:test_telephony_dial, _}
  end

  test "losing the WebRTC caller tears down the bridged phone without a browser hangup", ctx do
    %{run: run, dial: dial, leg: leg, client: client, channel: channel} = dial(ctx)
    assert :ok = OutgoingLeg.dispatch(leg, event(:answered), 2_000)
    socket = open_phone(ctx, run, dial)

    assert_receive {:ex_webrtc, ^client, {:data, ^channel, payload}}, 8_000
    assert %{"id" => "setup-ready", "type" => "bot-ready"} = JSON.decode!(payload)
    assert_receive {:test_phone_output, ^socket, _}, 2_000

    assert {:ok, %{connection: connection, attachment: %{admission: :main}}} =
             MediaSupervisor.snapshot(dial.leg_id)

    ref = Process.monitor(connection)
    assert {:ok, _} = Dialer.renew(ctx.scope, run.id, ctx.options)
    :ok = ExWebRTC.PeerConnection.close(client)
    assert %{run: %{reason: :disconnected}} = await(ctx, run.id, :ended, 19_000)
    assert_receive {:test_telephony_end_leg, end_leg}, 2_000
    assert end_leg.leg.leg_id == dial.leg_id
    assert_receive {:DOWN, ^ref, :process, ^connection, _}, 2_000
    assert {:error, :media_session_not_found} = MediaSupervisor.snapshot(dial.leg_id)
    refute_received {:test_telephony_dial, _}
  end

  defp phone_source(:direct), do: direct()

  defp phone_source(route) do
    src = direct()
    other = put_in(src.participants["desk"], [:connection, :number], "+15550001002")
    src = put_in(src, [:participants, "other"], other)

    if route == :backup do
      put_in(src, [:incoming_call, :phone_handler], %{fallback: "other"})
    else
      entry = %{
        type: "entry",
        wait_for_key_ms: 1000,
        on_no_key: "handoff",
        keypad_actions: %{caller: %{"1" => %{type: "transfer", participant: "other"}}}
      }

      entry =
        if route == :opening,
          do: Map.put(entry, :opening, %{type: "text", text: "GO"}),
          else: entry

      put_in(src, [:participants, "__entry__"], entry)
    end
  end
end
