defmodule Vxpipe.Console.Integration.FlowDialerPermissionTest do
  use ExUnit.Case, async: false
  import Vxpipe.Console.Test.FlowDialer
  import Vxpipe.Console.Test.FlowDialerBrowser
  alias Vxpipe.Console.Test.FlowDialerPhone, as: Phone
  alias Vxpipe.Persistence.Repo
  alias Vxpipe.Persistence.Schema.{Call, DialerRun}

  @moduletag :integration
  @moduletag :flow_dialer_browser
  @moduletag timeout: 90_000, capture_log: true

  setup do
    setup_editor() |> Phone.configure() |> saved(Phone.direct())
  end

  test "a cold wait sound and a staff call require a grant, and playback recovery reuses both",
       ctx do
    run_browser(ctx, fn browser ->
      click(browser, "Dialer")
      prompt(browser)
      evaluate(browser, "dialerProbe.answer(false)")
      wait_for(browser, "document.body.innerText.includes('Microphone blocked')")
      refute_started()

      prompt(browser)
      click(browser, "Cancel")
      evaluate(browser, "dialerProbe.answer(true)")
      wait_for(browser, "dialerProbe.microphones[0]?.readyState === 'ended'")
      refute_started()

      evaluate(browser, "dialerProbe.blockOnce = true")
      click(browser, "Start call")

      assert_receive {:test_opening_audio_fetch, "https://example.invalid/dialer-phone.wav", _},
                     5_000

      {dial, _} = Phone.ringing()
      assert dial.to == "+15550001001"

      wait_for(
        browser,
        "!!dialerProbe.blockedStream && document.body.innerText.includes('Enable sound')"
      )

      wait_for(browser, "!!document.querySelector('.dialer-details .vx-call-header')")
      [active] = runs()
      assert active.media_confirmed
      assert active.state == :active

      evaluate(
        browser,
        "dialerProbe.header = document.querySelector('.dialer-details .vx-call-header'); true"
      )

      click(browser, "Enable sound")
      wait_for(browser, "!dialerProbe.sinks[0].paused")

      assert evaluate(browser, """
             dialerProbe.sinks[0].srcObject === dialerProbe.blockedStream &&
               structuredProbe.peers.length === 1 && dialerProbe.header.isConnected &&
               structuredProbe.requests.filter(r => r.path.endsWith('/dialer/start')).length === 1
             """)

      click(browser, "End call")

      wait_for(
        browser,
        "document.querySelector('.dialer-call').textContent.includes('Call again')"
      )

      assert_receive {:test_telephony_end_leg, end_leg}, 2_000
      assert end_leg.leg.leg_id == dial.leg_id
      [ended] = runs()
      assert ended.room_id == active.room_id
      assert ended.state == :ended
      refute_received {:test_opening_audio_fetch, _, _}
      refute_received {:test_telephony_dial, _}
      refute Repo.exists?(Call)
    end)
  end

  test "losing edit access at the microphone prompt closes a late grant without dialing", ctx do
    run_browser(ctx, fn browser ->
      click(browser, "Dialer")
      prompt(browser)
      revoke_editing(ctx)
      evaluate(browser, "dialerProbe.answer(true)")
      wait_for(browser, "document.body.innerText.includes('You need edit access')")
      assert evaluate(browser, "dialerProbe.microphones[0].readyState === 'ended'")
      refute_started()
    end)
  end

  defp prompt(browser) do
    evaluate(browser, "dialerProbe.holdPermission = true")
    click(browser, "Start call")
    wait_for(browser, "typeof dialerProbe.answer === 'function'")
    refute_started()
  end

  defp refute_started do
    assert runs() == []
    refute_received {:test_opening_audio_fetch, _, _}
    refute_received {:test_telephony_dial, _}
  end

  defp runs, do: Enum.reject(Repo.all(DialerRun), &is_nil(&1.run_id))
end
