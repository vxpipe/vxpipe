defmodule Vxpipe.Console.Integration.FlowDialerReviewTest do
  use ExUnit.Case, async: false
  import Vxpipe.Console.Test.FlowDialer
  import Vxpipe.Console.Test.FlowDialerBrowser

  alias Vxpipe.Persistence.Repo
  alias Vxpipe.Persistence.Schema.{Call, DialerRun}

  @moduletag :integration
  @moduletag :flow_dialer_browser
  @moduletag timeout: 100_000, capture_log: true

  test "save, edit during a call, cancel a redial and replace the previous result" do
    ctx = setup_editor() |> saved(menu())

    run_browser(ctx, fn browser ->
      name = String.duplicate("Reception and appointments ", 7) <> "desk"
      click(browser, "Edit flow name")
      browser.(["find", "label", "Flow name", "fill", name])
      click(browser, "Save name")
      open_dialer(browser)
      assert evaluate(browser, "document.body.innerText.includes('No test calls yet')")
      refute Repo.exists?(DialerRun)

      click(browser, "Start call")
      wait_for(browser, "document.activeElement?.textContent === 'Cancel'")
      browser.(["press", "Escape"])
      wait_for(browser, "document.activeElement === document.querySelector('.dialer-call')")
      assert evaluate(browser, "document.querySelector('.dialer-heading h1').title") == name
      assert evaluate(browser, "dialerProbe.microphones.length === 0")

      refute evaluate(browser, """
             structuredProbe.requests.some(r =>
               r.method === 'PUT' || r.path.includes('/dialer/') || r.path.endsWith('/publish'))
             """)

      evaluate(browser, "dialerProbe.holdDraftSave({fail: true})")
      confirm_start(browser)
      wait_for(browser, "typeof dialerProbe.releaseSave === 'function'")
      wait_for(browser, "document.activeElement === document.querySelector('.dialer-panel')")
      evaluate(browser, "dialerProbe.releaseSave()")
      wait_for(browser, "!!document.querySelector('.dialer-controls [role=alert]')")
      wait_for(browser, "document.activeElement === document.querySelector('.dialer-call')")
      assert evaluate(browser, "document.querySelector('.dialer-heading h1').title") == name
      assert evaluate(browser, "dialerProbe.microphones.length === 0")
      refute Repo.exists?(DialerRun)

      confirm_start(browser)
      await_active(browser)
      wait_for(browser, "document.activeElement === document.querySelector('.dialer-call')")

      assert evaluate(browser, "structuredProbe.requests.filter(r => r.method === 'PUT').length") ==
               1

      refute evaluate(browser, "structuredProbe.requests.some(r => r.path.endsWith('/publish'))")
      [first] = runs()
      assert first.revision == ctx.scope.revision + 1
      click(browser, "Editor")
      wait_for(browser, "document.activeElement?.ariaLabel === 'Dialer'")
      click(browser, "Edit flow name")
      browser.(["find", "label", "Flow name", "fill", "Front desk "])
      browser.(["press", "1"])
      assert evaluate(browser, "document.activeElement.value === 'Front desk 1'")
      click(browser, "Cancel")
      open_dialer(browser)

      refute evaluate(
               browser,
               "structuredProbe.requests.some(r => r.path.endsWith('/dialer/press'))"
             )

      click(browser, "Key 1")

      wait_for(
        browser,
        "document.querySelector('.dialer-details').textContent.includes('order.callback = true')"
      )

      end_call(browser)
      click(browser, "Editor")
      open_dialer(browser)
      previous(browser)
      evaluate(browser, "dialerProbe.holdPermission = true")
      click(browser, "Start call")
      wait_for(browser, "typeof dialerProbe.answer === 'function'")
      previous(browser)
      click(browser, "Cancel")
      evaluate(browser, "dialerProbe.answer(true)")
      wait_for(browser, "dialerProbe.microphones[1]?.readyState === 'ended'")
      previous(browser)
      assert length(runs()) == 1

      start(browser)

      wait_for(
        browser,
        "!document.body.innerText.includes('order.callback = true') && !!document.querySelector('.vx-call-header')"
      )

      [next] = Enum.filter(runs(), &(&1.state == :active))
      assert next.revision == first.revision
      refute next.run_id == first.run_id
      refute next.room_id == first.room_id
      assert Repo.get!(DialerRun, first.id).review_replaced
      end_call(browser)
      revoke_editing(ctx)
      evaluate(browser, "window.dispatchEvent(new Event('online'))")
      wait_for(browser, "document.body.innerText.includes('You need edit access')")
      refute evaluate(browser, "!!document.querySelector('.dialer-details .vx-call-header')")
      refute Repo.exists?(Call)
    end)
  end

  test "reloading an active editor leaves its call and opens a fresh dialer", _ do
    ctx = setup_editor() |> saved(menu())

    run_browser(ctx, fn browser ->
      open_dialer(browser)
      start(browser)
      [active] = runs()
      assert active.state == :active
      browser.(["reload"])
      browser.(["wait", "button[aria-label=Dialer]"])
      open_dialer(browser)
      assert evaluate(browser, "document.body.innerText.includes('No test calls yet')")

      wait_until(
        fn -> Repo.get!(DialerRun, active.id) end,
        fn
          %{state: :ended, review_replaced: true} -> :ended
          _ -> nil
        end,
        System.monotonic_time(:millisecond) + 5_000
      )

      start(browser)
      [fresh] = Enum.filter(runs(), &(&1.state == :active))
      refute fresh.editor_digest == active.editor_digest
      refute fresh.run_id == active.run_id
      end_call(browser)
      refute Repo.exists?(Call)
    end)
  end

  test "a manual save can finish without answering the Dialer prompt" do
    ctx = setup_editor() |> saved(menu())

    run_browser(ctx, fn browser ->
      click(browser, "Edit flow name")
      browser.(["find", "label", "Flow name", "fill", "Manual save before calling"])
      click(browser, "Save name")
      wait_for(browser, "!document.querySelector('[role=dialog]')")
      evaluate(browser, "dialerProbe.holdDraftSave()")
      click(browser, "More actions")
      browser.(["find", "role", "menuitem", "click", "--name", "Save as draft", "--exact"])

      wait_for(
        browser,
        "typeof dialerProbe.releaseSave === 'function' && !document.querySelector('[role=menu]')"
      )

      open_dialer(browser)
      click(browser, "Start call")
      wait_for(browser, "document.activeElement?.textContent === 'Cancel'")

      evaluate(browser, "dialerProbe.releaseSave()")
      wait_for(browser, "document.querySelector('.dialer-draft').textContent === 'Saved draft'")

      assert evaluate(
               browser,
               "document.querySelector('[role=alertdialog]')?.dataset.state === 'open'"
             )

      assert evaluate(browser, "document.activeElement?.textContent === 'Cancel'")
      assert evaluate(browser, "dialerProbe.microphones.length === 0")
      refute Repo.exists?(DialerRun)

      browser.(["press", "Tab"])
      browser.(["press", "Enter"])
      await_active(browser)

      assert evaluate(browser, "structuredProbe.requests.filter(r => r.method === 'PUT').length") ==
               1

      [run] = runs()
      assert run.revision == ctx.scope.revision + 1
      end_call(browser)
    end)
  end

  defp open_dialer(browser) do
    wait_for(browser, "!document.querySelector('[role=dialog]')")
    click(browser, "Dialer")

    wait_for(
      browser,
      "document.activeElement === document.querySelector('.dialer-heading button')"
    )
  end

  defp confirm_start(browser) do
    click(browser, "Start call")
    wait_for(browser, "document.activeElement?.textContent === 'Cancel'")
    browser.(["press", "Tab"])
    wait_for(browser, "document.activeElement?.textContent === 'Save draft & Proceed'")
    browser.(["press", "Enter"])
  end

  defp start(browser) do
    click(browser, "Start call")
    await_active(browser)
  end

  defp await_active(browser) do
    wait_for(browser, "document.querySelector('.dialer-call').textContent.includes('End call')")
  end

  defp end_call(browser) do
    click(browser, "End call")
    wait_for(browser, "document.querySelector('.dialer-call').textContent.includes('Call again')")
    refute evaluate(browser, "!!document.querySelector('.dialer-controls [role=alert]')")
  end

  defp previous(browser) do
    wait_for(browser, """
    document.body.innerText.includes('Previous call') &&
      document.querySelector('.dialer-details').textContent.includes('order.callback = true')
    """)
  end

  defp runs, do: Enum.reject(Repo.all(DialerRun), &is_nil(&1.run_id))
end
