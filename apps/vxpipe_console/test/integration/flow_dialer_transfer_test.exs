defmodule Vxpipe.Console.Integration.FlowDialerTransferTest do
  use ExUnit.Case, async: false
  import Vxpipe.Console.Test.FlowDialer
  import Vxpipe.Console.Test.FlowDialerBrowser
  import Vxpipe.Console.Test.FlowDialerPhone
  alias Vxpipe.CallEngine
  alias Vxpipe.CallEngine.TestTextToSpeechTransport, as: Voice
  alias Vxpipe.Console.FlowDialerJSON
  alias Vxpipe.Gateway.{Dialer, TelnyxFixture, TestTelephonySocket}
  alias Vxpipe.Gateway.Telephony.{LegSupervisor, MediaSupervisor, OutgoingLeg}
  alias Vxpipe.Persistence.Repo
  alias Vxpipe.Persistence.Schema.{Call, DialerRun, DialerTransfer}

  @moduletag :integration
  @moduletag capture_log: true, timeout: 45_000
  @notice "Specialist only notice"

  setup tags do
    ctx = configure(setup_editor(), carrier_mode: Map.get(tags, :carrier_mode, "observer"))
    saved(ctx, target(Map.get(tags, :ring_time, 20_000)))
  end

  test "only the staff phone can accept the private briefing and reconcile key six", ctx do
    {%{run: run, client: client, channel: channel, request: request, dial: dial}, socket, voice} =
      begin_briefing(ctx)

    send_digit(socket, 50)
    refute_bridged(ctx, run, request, dial)
    complete_notice(voice)
    await_ready(dial)
    {:ok, %{activation_id: current}} = Dialer.status(ctx.scope, run.id, ctx.options)
    caller = press(run, current, 3, "1")

    assert {:ok, %{status: :ignored, reason: "transfer_in_progress"}} =
             Dialer.press(ctx.scope, run.id, caller, ctx.options)

    refute_bridged(ctx, run, request, dial)
    assert_private(ctx, run)
    send_digit(socket, 100)
    assert %{status: :applied} = settled(ctx, run.id, request)
    assert {:ok, %{attachment: %{admission: :main}}} = MediaSupervisor.snapshot(dial.leg_id)
    assert {:ok, %{status: :applied}} = Dialer.press(ctx.scope, run.id, request, ctx.options)
    assert_private(ctx, run)
    assert {:ok, _} = Dialer.stop(ctx.scope, run.id, :hangup, ctx.options)
    await(ctx, run.id, :ended)
    assert_receive {:test_telephony_end_leg, end_leg}, 2_000
    assert end_leg.leg.leg_id == dial.leg_id
    assert_private(ctx, run)
    refute_received {:ex_webrtc, ^client, {:data, ^channel, _}}
    refute_received {:test_telephony_dial, _}
  end

  @tag :flow_dialer_browser
  @tag timeout: 90_000
  test "Chrome sees the transfer once, never the private briefing, and loses the call on revocation",
       ctx do
    run_browser(ctx, fn browser ->
      evaluate(
        browser,
        "dialerProbe.watchTraffic(['#{@notice}', 'Please press 1', 'synthetic-saved-phone-speech'])"
      )

      click(browser, "Dialer")
      click(browser, "Start call")
      # The handshake can precede the status poll that replaces Entry's menu.
      wait_for(browser, """
      dialerProbe.menuReady && !!document.querySelector('button[aria-label="Key 6"]:enabled')
      """)

      click(browser, "Key 6")
      {dial, leg} = ringing()
      [row] = Repo.all(DialerRun)
      assert :ok = OutgoingLeg.dispatch(leg, event(:answered), 2_000)
      socket = open_phone(ctx, row, dial)
      assert_receive {:test_tts_control, voice, speak}, 4_000
      assert JSON.decode!(speak)["text"] =~ @notice
      assert_receive {:test_tts_control, ^voice, _}, 2_000

      # Force a fresh read while the private briefing is pending. A poll that
      # started before the staff leg answered does not establish isolation.
      assert {:ok, %{attachment: %{admission: :transfer_preparation}}} =
               MediaSupervisor.snapshot(dial.leg_id)

      evaluate(browser, "dialerProbe.briefing = true; window.dispatchEvent(new Event('online'))")
      wait_for(browser, "dialerProbe.inspectedBriefing === true")
      observed = evaluate(browser, "dialerProbe.briefing = false; dialerProbe.observations")
      refute evaluate(browser, "dialerProbe.leaked")
      complete_notice(voice)
      await_ready(dial)
      send_digit(socket, 100)

      wait_for(browser, """
      ((text) => text.includes('Keypad press 6') && text.includes('Transfer to Desk · completed'))
        (document.querySelector('.dialer-details').textContent)
      """)

      assert evaluate(browser, """
             ((text) => ['Keypad press 6', 'Transfer to Desk · started', 'Desk joined', 'Transfer to Desk · completed'].every(label =>
                 text.split(label).length === 2))(document.querySelector('.dialer-details').textContent)
             """)

      assert {:ok, %{attachment: %{admission: :main}}} = MediaSupervisor.snapshot(dial.leg_id)
      assert evaluate(browser, "dialerProbe.observations") > observed
      revoke_editing(ctx)
      evaluate(browser, "window.dispatchEvent(new Event('online'))")
      wait_for(browser, "document.body.innerText.includes('You need edit access')")
      wait_for(browser, "dialerProbe.microphones[0].readyState === 'ended'")
      assert_receive {:test_telephony_end_leg, end_leg}, 3_000
      assert end_leg.leg.leg_id == dial.leg_id

      assert evaluate(browser, """
             !document.querySelector('.dialer-details .vx-call-header') &&
               !dialerProbe.leaked && dialerProbe.subscriptions === 0 &&
               !dialerProbe.containsPrivate(JSON.stringify(structuredProbe.events)) &&
               !structuredProbe.requests.some(r => r.path.split('/').includes('calls')) &&
               structuredProbe.events.every(e => ['bot-ready', 'signalling'].includes(e.type))
             """)

      refute_received {:test_telephony_dial, _}
      refute Repo.exists?(Call)
    end)
  end

  test "a busy destination fails the transfer once and preserves the caller menu", ctx do
    %{run: run, request: request, leg: leg} = ring(ctx)
    assert :ok = OutgoingLeg.dispatch(leg, event(:ended, end_reason: :busy), 2_000)
    assert_caller_recovers(ctx, run, request)
  end

  test "staff hanging up during the private notice returns control to the caller menu", ctx do
    {%{run: run, request: request, leg: leg, dial: dial}, _socket, _voice} = begin_briefing(ctx)
    assert {:ok, %{connection: staff}} = MediaSupervisor.snapshot(dial.leg_id)
    ref = Process.monitor(staff)
    assert :ok = OutgoingLeg.dispatch(leg, event(:ended, end_reason: :hangup), 2_000)
    assert_receive {:DOWN, ^ref, :process, ^staff, _}, 3_000
    assert_caller_recovers(ctx, run, request)
  end

  test "losing staff media leaves the caller connected until the accepted phone hangs up", ctx do
    {%{run: run, request: request, dial: dial, leg: leg}, socket, voice} = begin_briefing(ctx)
    complete_notice(voice)
    await_ready(dial)
    send_digit(socket, 100)
    assert %{status: :applied} = settled(ctx, run.id, request)

    assert {:ok, %{connection: staff, attachment: %{admission: :main}}} =
             MediaSupervisor.snapshot(dial.leg_id)

    ref = Process.monitor(staff)
    :ok = GenServer.stop(socket)
    assert_receive {:DOWN, ^ref, :process, ^staff, _}, 3_000
    assert {:ok, room_ref} = CallEngine.monitor_room(ctx.tenant, run.room_id, run.incarnation_id)
    assert {:ok, _} = Dialer.renew(ctx.scope, run.id, ctx.options)
    assert {:ok, %{media: :connected}} = Dialer.status(ctx.scope, run.id, ctx.options)
    assert :ok = OutgoingLeg.dispatch(leg, event(:ended, end_reason: :hangup), 2_000)
    assert_receive {:DOWN, ^room_ref, :process, _, {:shutdown, :remote_hangup}}, 3_000
    assert %{run: %{reason: :remote_ended}} = await(ctx, run.id, :ended)
    assert_private(ctx, run)
    refute_received {:test_telephony_dial, _}
  end

  test "a renewed caller disappearing while staff rings withdraws the pending key", ctx do
    %{run: run, client: client, request: request, dial: dial, leg: leg} = ring(ctx)
    assert :ok = OutgoingLeg.await(leg, 2_000)
    assert {:ok, _} = Dialer.renew(ctx.scope, run.id, ctx.options)
    :ok = ExWebRTC.PeerConnection.close(client)
    assert %{run: %{reason: :disconnected}} = await(ctx, run.id, :ended, 19_000)
    assert_receive {:test_telephony_end_leg, end_leg}, 2_000
    assert end_leg.leg.leg_id == dial.leg_id

    assert {:ok, %{status: state}} =
             Dialer.key_status(ctx.scope, run.id, request.command_id, ctx.options)

    assert state in [:failed, :unconfirmed]
    assert :ok = OutgoingLeg.dispatch(leg, event(:ended, end_reason: :hangup), 2_000)
    assert {:error, :media_session_not_found} = MediaSupervisor.snapshot(dial.leg_id)
    refute_received {:test_telephony_end_leg, _}
    refute_received {:test_telephony_dial, _}
  end

  @tag carrier_mode: "unknown", ring_time: 5_000
  test "a missing dial response and a late answer cannot create a second staff call", ctx do
    %{run: run, request: request, dial: dial, leg: leg} = ring(ctx)
    assert {:ok, :unknown} = OutgoingLeg.await(leg, 2_000)
    assert {:ok, _} = Dialer.stop(ctx.scope, run.id, :hangup, ctx.options)
    await(ctx, run.id, :ended)
    ref = Process.monitor(leg)

    assert {:error, :telephony_leg_mismatch} =
             OutgoingLeg.dispatch(leg, event(:answered), 2_000)

    answer = event(:answered, leg_id: dial.leg_id, from: dial.from, to: dial.to)
    assert :ok = OutgoingLeg.dispatch(leg, answer, 2_000)
    assert_receive {:test_telephony_end_leg, end_leg}, 2_000
    assert end_leg.leg.leg_id == dial.leg_id
    assert :ok = OutgoingLeg.dispatch(leg, event(:ended, end_reason: :hangup), 2_000)
    assert_receive {:DOWN, ^ref, :process, ^leg, :normal}, 2_000
    assert {:ok, %{status: state}} = Dialer.press(ctx.scope, run.id, request, ctx.options)
    assert state in [:failed, :unconfirmed]
    assert Repo.aggregate(DialerTransfer, :count) == 1
    refute_received {:test_telephony_end_leg, _}
    refute_received {:test_telephony_dial, _}
  end

  @tag ring_time: 5_000
  test "the staff timeout cancels exactly one unanswered call", ctx do
    %{run: run, request: request, dial: dial, leg: leg, pressed_at: pressed_at} = ring(ctx)
    assert dial.limits.ring == 5
    assert_receive {:test_telephony_end_leg, end_leg}, 7_000
    assert System.monotonic_time(:millisecond) - pressed_at >= 5_000
    assert end_leg.leg.leg_id == dial.leg_id
    assert :ok = OutgoingLeg.dispatch(leg, event(:ended, end_reason: :no_answer), 2_000)
    assert %{status: :failed} = result = settled(ctx, run.id, request)
    assert {:ok, ^result} = Dialer.press(ctx.scope, run.id, request, ctx.options)
    assert {:ok, %{media: :connected}} = Dialer.status(ctx.scope, run.id, ctx.options)
    assert {:ok, _} = Dialer.stop(ctx.scope, run.id, :hangup, ctx.options)
    await(ctx, run.id, :ended)
    refute_received {:test_telephony_end_leg, _}
    refute_received {:test_telephony_dial, _}
  end

  defp ring(ctx) do
    %{run: run, client: client, channel: channel} = call = begin_call(ctx)
    assert_receive {:ex_webrtc, ^client, {:data, ^channel, payload}}, 8_000
    assert %{"id" => "setup-ready", "type" => "bot-ready"} = JSON.decode!(payload)
    {:ok, %{activation_id: activation}} = Dialer.status(ctx.scope, run.id, ctx.options)
    request = press(run, activation, 1, "6")
    pressed_at = System.monotonic_time(:millisecond)
    assert {:ok, %{status: :pending}} = Dialer.press(ctx.scope, run.id, request, ctx.options)
    assert_receive {:test_telephony_dial, dial}, 5_000
    assert dial.from == "+15550001000"
    assert dial.to == "+15550001001"
    assert {:ok, leg} = LegSupervisor.lookup_outgoing(dial.leg_id)
    assert {:ok, %{status: :pending}} = Dialer.press(ctx.scope, run.id, request, ctx.options)
    conflicting = press(run, activation, 2, "6")

    assert {:ok, %{status: :ignored, reason: "transfer_in_progress"}} =
             Dialer.press(ctx.scope, run.id, conflicting, ctx.options)

    assert {:ok, %{status: :pending}} =
             Dialer.key_status(ctx.scope, run.id, request.command_id, ctx.options)

    assert Repo.get!(DialerTransfer, dial.leg_id).run_id == run.run_id
    Map.merge(call, %{request: request, dial: dial, leg: leg, pressed_at: pressed_at})
  end

  defp begin_briefing(ctx) do
    %{run: run, request: request, dial: dial, leg: leg} = call = ring(ctx)
    assert :ok = OutgoingLeg.dispatch(leg, event(:answered), 2_000)
    socket = open_phone(ctx, run, dial)
    assert_receive {:test_tts_control, voice, speak}, 4_000
    assert %{"type" => "Speak", "text" => text} = JSON.decode!(speak)
    assert text =~ @notice
    assert text =~ "Please press 1"
    assert_receive {:test_tts_control, ^voice, flush}, 2_000
    assert %{"type" => "Flush"} = JSON.decode!(flush)
    refute_bridged(ctx, run, request, dial)
    {call, socket, voice}
  end

  defp assert_caller_recovers(ctx, run, request) do
    assert %{status: :failed} = result = settled(ctx, run.id, request)
    assert {:ok, ^result} = Dialer.press(ctx.scope, run.id, request, ctx.options)

    assert {:ok, %{media: :connected, activation_id: active}} =
             Dialer.status(ctx.scope, run.id, ctx.options)

    assert {:ok, %{status: :applied}} =
             Dialer.press(ctx.scope, run.id, press(run, active, 3, "1"), ctx.options)

    assert_private(ctx, run)
    assert {:ok, _} = Dialer.stop(ctx.scope, run.id, :hangup, ctx.options)
    await(ctx, run.id, :ended)
    refute_received {:test_telephony_dial, _}
  end

  defp assert_private(ctx, run) do
    {:ok, view} = Dialer.observe(ctx.scope, run.id, nil, ctx.options)
    body = JSON.encode!(FlowDialerJSON.render(view))
    refute String.contains?(body, [@notice, "Please press 1", "synthetic-saved-phone-speech"])
    refute Repo.exists?(Call)
  end

  defp send_digit(socket, seq) do
    body =
      TelnyxFixture.body("media-dtmf", %{
        "digit" => "1",
        "stream_id" => "editor-outbound",
        "sequence_number" => seq
      })

    assert {:ok, _} = TestTelephonySocket.input(socket, {body, opcode: :text})
  end

  defp refute_bridged(ctx, run, request, dial) do
    assert {:ok, %{attachment: %{admission: :transfer_preparation}}} =
             MediaSupervisor.snapshot(dial.leg_id)

    assert {:ok, %{status: :pending}} =
             Dialer.key_status(ctx.scope, run.id, request.command_id, ctx.options)
  end

  defp await_ready(dial) do
    wait_until(
      fn -> MediaSupervisor.snapshot(dial.leg_id) end,
      fn
        {:ok, %{transfer_acceptance_ready?: true}} -> :ready
        _ -> nil
      end,
      System.monotonic_time(:millisecond) + 4_000
    )
  end

  defp complete_notice(voice) do
    Voice.deliver_control(
      voice,
      ~s({"type":"SpeechStarted","request_id":"req","speech_id":"notice"})
    )

    Voice.deliver_audio(voice, :binary.copy(<<1_000::little-signed-16>>, 960))

    Voice.deliver_control(
      voice,
      ~s({"type":"SpeechMetadata","request_id":"req","speech_id":"notice"})
    )
  end

  defp target(ring_time) do
    phone =
      direct().participants["desk"]
      |> Map.merge(%{description: "Staff", transfer_notice: @notice})
      |> put_in([:connection, :ring_timeout_ms], ring_time)

    voice = %{
      provider: "deepgram",
      model: "flux-test-voice",
      credential_name: "saved-phone",
      options: %{encoding: "linear16", sample_rate: 48_000}
    }

    menu()
    |> put_in([:defaults, :capabilities, :text_to_speech], voice)
    |> update_in([:participants], &Map.delete(&1, "billing"))
    |> put_in([:participants, "desk"], phone)
    |> put_in([:participants, "agent", :transfers], ["desk"])
    |> put_in([:participants, "agent", :keypad_actions, :caller, "6", :participant], "desk")
  end
end
