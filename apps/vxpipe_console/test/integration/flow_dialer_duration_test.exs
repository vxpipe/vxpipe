defmodule Vxpipe.Console.Integration.FlowDialerDurationTest do
  use ExUnit.Case, async: false
  import Vxpipe.Console.Test.FlowDialer
  import Vxpipe.Console.Test.FlowDialerBrowser

  alias Vxpipe.CallEngine
  alias Vxpipe.Persistence.Repo
  alias Vxpipe.Persistence.Schema.{Call, DialerRun}

  @moduletag :integration
  @moduletag :flow_dialer_browser
  @moduletag timeout: 270_000, capture_log: true
  @duration 195_000

  test "a muted browser can use the same call past three minutes until the flow limit" do
    # Keep the independent agent idle policy outside the measured interval.
    engine = Application.fetch_env!(:vxpipe_call_engine, CallEngine.Application)

    Application.put_env(
      :vxpipe_call_engine,
      CallEngine.Application,
      put_in(engine, [:call_lifecycle, :idle_timeout_ms], 240_000)
    )

    on_exit(fn -> Application.put_env(:vxpipe_call_engine, CallEngine.Application, engine) end)

    ctx = setup_editor(ownership_timeout: 280_000)
    ctx = %{ctx | options: Keyword.put(ctx.options, :dialer_check_ms, 2_000)}
    # The Morse decoder bounds even continuous silence as an undecided input.
    draft =
      menu()
      |> put_in([:defaults, :capabilities, :speech_to_text, :options], %{
        maximum_utterance_ms: 240_000
      })
      |> Map.put(:limits, %{max_duration_ms: @duration})

    ctx = saved(ctx, draft)

    run_browser(ctx, fn browser ->
      click(browser, "Dialer")
      click(browser, "Start call")
      wait_for(browser, "structuredProbe.events.some(e => e.type === 'bot-ready')")

      wait_for(
        browser,
        "!!document.querySelector('button[aria-label=\"Mute microphone\"]:enabled')"
      )

      click(browser, "Mute microphone")
      [initial] = Repo.all(DialerRun)
      assert initial.max_duration_ms == @duration

      {:ok, ref} =
        CallEngine.monitor_room_completion(ctx.tenant, initial.room_id, initial.incarnation_id)

      refute_receive {:DOWN, ^ref, :process, _, _}, 181_000
      [live] = Repo.all(DialerRun)
      assert live.state == :active
      assert live.run_id == initial.run_id
      assert DateTime.after?(live.lease_until, initial.lease_until)
      assert live.expires_at == initial.expires_at
      refute evaluate(browser, "!!document.querySelector('[role=dialog], dialog[open]')")

      assert evaluate(
               browser,
               "!dialerProbe.microphones[0].enabled && structuredProbe.peers.length === 1"
             )

      click(browser, "Key 1")

      wait_for(
        browser,
        "document.querySelector('.dialer-controls').textContent.includes('Key 1 applied')"
      )

      assert_receive {:DOWN, ^ref, :process, _, _}, 20_000

      wait_for(
        browser,
        "document.querySelector('.dialer-call').textContent.includes('Call again')"
      )

      [ended] = Repo.all(DialerRun)
      assert ended.run_id == initial.run_id
      assert ended.reason == :limit
      assert DateTime.diff(ended.ended_at, ended.created_at, :millisecond) >= @duration
      assert evaluate(browser, "dialerProbe.microphones[0].readyState === 'ended'")
      refute Repo.exists?(Call)
    end)
  end
end
