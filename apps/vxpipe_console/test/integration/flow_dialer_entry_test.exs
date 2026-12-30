defmodule Vxpipe.Console.Integration.FlowDialerEntryTest do
  use ExUnit.Case, async: false
  import Vxpipe.Console.Test.FlowDialer
  import Vxpipe.Console.Test.FlowDialerBrowser

  alias Vxpipe.Persistence.Repo
  alias Vxpipe.Persistence.Schema.{Call, DialerRun}
  @moduletag :integration
  @moduletag :flow_dialer_browser
  @moduletag timeout: 90_000, capture_log: true

  for action <- ["hangup", "handoff"], opening <- [false, true] do
    @action action
    @opening opening

    test "blocked playback preserves no-key #{action} with opening #{opening}" do
      ctx = setup_editor() |> saved(entry(@action, @opening))

      run_browser(ctx, fn browser ->
        click(browser, "Dialer")
        evaluate(browser, "dialerProbe.blockOnce = true")
        click(browser, "Start call")

        wait_for(
          browser,
          "document.querySelector('.dialer-call').textContent.includes('End call')"
        )

        wait_for(browser, """
        !!dialerProbe.blockedStream && dialerProbe.sinks[0].srcObject === dialerProbe.blockedStream &&
          dialerProbe.sinks[0].paused && document.body.innerText.includes('Enable sound')
        """)

        check_outcome(browser, @action)

        assert evaluate(browser, """
               structuredProbe.peers.length === 1 && dialerProbe.microphones[0].readyState === 'ended' &&
                 structuredProbe.requests.filter(r => r.path.endsWith('/dialer/start')).length === 1
               """)

        [run] = Repo.all(DialerRun)
        assert run.media_confirmed
        assert run.state == :ended
        refute Repo.exists?(Call)
      end)
    end
  end

  defp check_outcome(browser, "hangup") do
    wait_for(browser, "document.querySelector('.dialer-call').textContent.includes('Call again')")
    [run] = Repo.all(DialerRun)
    assert run.reason == :no_key_pressed

    wait_for(
      browser,
      "document.querySelector('.vx-call-header').textContent.includes('no key pressed')"
    )

    refute evaluate(browser, "!!document.querySelector('.dialer-controls [role=alert]')")
    refute evaluate(browser, "structuredProbe.events.some(e => e.type === 'bot-ready')")
  end

  defp check_outcome(browser, "handoff") do
    wait_for(
      browser,
      "document.querySelector('.dialer-details').textContent.includes('Agent joined')"
    )

    wait_for(browser, "structuredProbe.events.some(e => e.type === 'bot-ready')")
    assert evaluate(browser, "dialerProbe.sinks[0].paused")
    click(browser, "End call")
    wait_for(browser, "document.querySelector('.dialer-call').textContent.includes('Call again')")
  end

  defp entry(action, opening) do
    settings = %{
      type: "entry",
      wait_for_key_ms: 1500,
      on_no_key: action,
      keypad_actions: %{caller: %{"8" => %{type: "transfer", participant: "billing"}}}
    }

    settings =
      if opening, do: Map.put(settings, :opening, %{type: "text", text: "GO"}), else: settings

    put_in(menu(), [:participants, "__entry__"], settings)
  end
end
