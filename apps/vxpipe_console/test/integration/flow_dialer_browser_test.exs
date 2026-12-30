defmodule Vxpipe.Console.Integration.FlowDialerBrowserTest do
  use ExUnit.Case, async: false
  import Vxpipe.Console.Test.FlowDialer
  import Vxpipe.Console.Test.FlowDialerBrowser

  alias Vxpipe.Persistence.Repo
  alias Vxpipe.Persistence.Schema.{Call, DialerRun}

  @moduletag :integration
  @moduletag :flow_dialer_browser
  @moduletag timeout: 120_000, capture_log: true

  # Requires the production Console assets from mix assets.build.
  test "an editor hears Entry and an agent, speaks, uses the keypad and reviews a private call" do
    ctx = setup_editor() |> saved(voice_menu())

    run_browser(ctx, fn browser ->
      assert evaluate(browser, "dialerProbe.microphones.length === 0")
      click(browser, "Dialer")
      refute Repo.exists?(DialerRun)
      evaluate(browser, "dialerProbe.blockOnce = true")
      click(browser, "Start call")
      wait_for(browser, "document.querySelector('.dialer-call').textContent.includes('End call')")
      [run] = Repo.all(DialerRun)
      assert run.media_confirmed
      refute Repo.exists?(Call)
      navigate_entry(browser)
      talk(browser)
      check_menu(browser)
      check_review(browser)
      refute Repo.exists?(Call)
    end)
  end

  defp navigate_entry(browser) do
    wait_for(browser, "structuredProbe.speechFrames > 20 && dialerProbe.sinks[0].paused")
    click(browser, "Enable sound")
    wait_for(browser, "!dialerProbe.sinks[0].paused && structuredProbe.speechFrames > 30")
    assert evaluate(browser, "dialerProbe.sinks[0].srcObject === dialerProbe.blockedStream")
    refute evaluate(browser, "structuredProbe.events.some(e => e.type === 'bot-ready')")
    click(browser, "Key 5")

    wait_for(
      browser,
      "document.querySelector('.dialer-controls').textContent.includes('opening was still playing')"
    )

    wait_for(browser, "performance.now() - structuredProbe.lastSpeechAt > 1250")
    refute evaluate(browser, "structuredProbe.events.some(e => e.type === 'bot-ready')")
    evaluate(browser, "structuredProbe.begin('agent')")
    click(browser, "Key 5")
    wait_for(browser, "structuredProbe.events.some(e => e.type === 'bot-ready')")

    wait_for(
      browser,
      "document.querySelector('.dialer-details').textContent.includes('Entry left')"
    )

    hear(browser, "READY")
  end

  defp talk(browser) do
    assert evaluate(browser, "dialerProbe.speak()")
    assert_receive {:test_agent_runtime_stream, model, input}, 8_000
    caller = List.last(input.messages)
    assert caller.origin == :caller
    assert JSON.decode!(caller.content)["message"] == "HI"
    assert evaluate(browser, "dialerProbe.restore()")
    evaluate(browser, "structuredProbe.begin('reply')")

    Vxpipe.Console.TestDataRequestFlow.reply(
      model,
      input.correlation.tool_context.agent_participant_id,
      "speaker",
      "HELLO"
    )

    hear(browser, "HELLO")

    assert evaluate(
             browser,
             "document.querySelector('.dialer-details').textContent.includes('HI')"
           )
  end

  defp hear(browser, text) do
    wait_for(browser, """
    document.querySelector('.dialer-details').textContent.includes('#{text}') &&
      !dialerProbe.sinks[0].paused && !dialerProbe.sinks[0].muted &&
      structuredProbe.cases.at(-1).audioFrames > 45 &&
      performance.now() - structuredProbe.lastSpeechAt > 800
    """)
  end

  defp check_menu(browser) do
    click(browser, "Key 1")

    wait_for(
      browser,
      "document.querySelector('.dialer-controls').textContent.includes('Key 1 applied')"
    )

    wait_for(
      browser,
      "document.querySelector('.dialer-details').textContent.includes('order.callback = true')"
    )

    click(browser, "Variables")

    wait_for(browser, """
    [...document.querySelectorAll('.vx-variables dt')].some(item =>
      item.textContent.trim() === 'callback' && item.nextElementSibling?.textContent.trim() === 'true' &&
      item.querySelector('button').ariaLabel === 'Show where this was set: Keypad press 1 by Caller')
    """)

    click(browser, "Conversation")
    click(browser, "Editor")
    click(browser, "Mute microphone")
    assert evaluate(browser, "!dialerProbe.microphones[0].enabled && !dialerProbe.sinks[0].muted")
    click(browser, "Dialer")
    click(browser, "Unmute microphone")
    assert evaluate(browser, "dialerProbe.microphones[0].enabled")
    click(browser, "Turn speaker off")
    assert evaluate(browser, "dialerProbe.microphones[0].enabled && dialerProbe.sinks[0].muted")
    click(browser, "Turn speaker on")
    assert evaluate(browser, "!dialerProbe.sinks[0].muted")
    click(browser, "Key 6")

    wait_for(
      browser,
      "document.querySelector('.dialer-details').textContent.includes('Transfer to Billing · completed')"
    )

    wait_for(browser, billing_presence("connected"))
    # The room settles a transfer key after recording transfer completion.
    # An observer may receive the two facts in separate snapshots.
    wait_for(
      browser,
      "document.querySelector('.dialer-details').textContent.includes('Keypad press 6')"
    )

    assert evaluate(browser, """
           ((text) => text.split('Keypad press 6').length === 2 &&
             text.indexOf('Keypad press 6') < text.indexOf('Transfer to Billing · started'))
             (document.querySelector('.dialer-details').textContent)
           """)

    assert evaluate(
             browser,
             "document.querySelector('.vx-call-header time').textContent.match(/^[0-9]+:[0-9]{2}$/) !== null"
           )
  end

  defp check_review(browser) do
    browser.(["set", "viewport", "390", "844"])
    click(browser, "End call")
    wait_for(browser, "document.querySelector('.dialer-call').textContent.includes('Call again')")
    click(browser, "Editor")
    click(browser, "Dialer")
    browser.(["set", "viewport", "1360", "900"])

    assert evaluate(
             browser,
             "document.querySelector('.dialer-details').textContent.includes('Previous call')"
           )

    wait_for(browser, billing_presence("left"))

    refute evaluate(
             browser,
             "!!document.querySelector('.dialer-details .vx-presence.vx-connected')"
           )

    assert evaluate(browser, """
           structuredProbe.peers.length === 1 && structuredProbe.peers[0].connectionState === 'closed' &&
             dialerProbe.microphones.length === 1 && dialerProbe.microphones[0].readyState === 'ended' &&
             dialerProbe.sinks[0].srcObject === null
           """)

    assert evaluate(
             browser,
             "structuredProbe.events.every(e => ['bot-ready', 'signalling'].includes(e.type))"
           )

    refute evaluate(
             browser,
             "structuredProbe.requests.some(r => r.path.split('/').includes('calls'))"
           )
  end

  defp billing_presence(state) do
    """
    [...document.querySelectorAll('.dialer-details .vx-participant-summary')].some(item =>
      item.querySelector('strong').textContent === 'Billing' && item.querySelector('.vx-presence.vx-#{state}'))
    """
  end

  defp voice_menu do
    menu()
    |> put_in(
      [:defaults, :capabilities, :speech_to_text, :options],
      %{
        unit_duration_ms: 60,
        end_gap_units: 9,
        window_duration_ms: 20,
        detection_threshold: 2400,
        frequency_tolerance_hz: 250
      }
    )
    |> put_in([:participants, "__entry__"], %{
      type: "entry",
      wait_for_key_ms: 15_000,
      on_no_key: "hangup",
      opening: %{type: "text", text: "WELCOME"},
      keypad_actions: %{caller: %{"5" => %{type: "transfer", participant: "agent"}}}
    })
    |> put_in([:participants, "agent", :first_message], %{mode: "fixed", text: "READY"})
  end
end
