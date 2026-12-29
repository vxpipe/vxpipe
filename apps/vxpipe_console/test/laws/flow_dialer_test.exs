defmodule Vxpipe.Console.FlowDialerTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  @moduletag :laws

  # Model the proposed view contract. A mounted inspection can belong to a prior call.
  # React interaction tests exercise the actual controls. No media or server grant is modeled.
  def controls(mode, phase, _has_details, blocked) do
    cond do
      mode != :dialer -> :hidden
      phase == :active -> :keypad
      phase == :request_audio or phase == :connecting -> :cancel
      phase == :ending or phase == :saving or blocked -> :disabled
      true -> :start
    end
  end

  # A repeated Enter activates the focused HTML button unless default activation is stopped.
  def press(active, interrupted, repeat), do: active and not interrupted and not repeat

  laws "only a distinct intentional press can reach the connected caller" do
    law(once(), expects: press(true, false, false) == true)
    law(interrupted(repeat), expects: press(true, true, repeat) == false)
    law(repeated(), expects: press(true, false, true) == false)
    law(inactive(interrupted, repeat), expects: press(false, interrupted, repeat) == false)
  end

  # A non-web caller reports the synthetic origin. The receiving route is never its identity.
  def caller_number(web, _route), do: if(web, do: nil, else: :test_number)

  laws "the preview keeps reported and receiving numbers separate" do
    law(browser(route), expects: caller_number(true, route) == nil)
    law(phone(route), expects: caller_number(false, route) == :test_number)
  end

  # The editor reconciles an ambiguous creation before deciding whether another
  # write is needed. A second edit after the retry click withdraws publication.
  def retry_action(version, submitted, action),
    do: if(version == submitted, do: action, else: :save)

  laws "a failed publication grants no publish intent to later edits" do
    law(edited_retry(), expects: retry_action(2, 1, :publish) == :save)
    law(same_retry(), expects: retry_action(1, 1, :publish) == :publish)
  end

  def after_recovery(current, dirty, publish) do
    cond do
      not current -> :hold
      dirty -> :append
      publish -> :publish
      true -> :hold
    end
  end

  laws "a recovered creation is never a new POST or an implicit publication" do
    law(changed(dirty, publish), expects: after_recovery(false, dirty, publish) == :hold)
    law(recovered(), expects: after_recovery(true, false, false) == :hold)
    law(append(publish), expects: after_recovery(true, true, publish) == :append)
    law(explicit(), expects: after_recovery(true, false, true) == :publish)
  end

  # A save completion is relevant only while its start request is still pending.
  def after_save(requested, result) do
    if requested and result == :saved, do: :request_audio, else: :idle
  end

  laws "an automatic save can only start one requested call from a clean draft" do
    law(saved(), expects: after_save(true, :saved) == :request_audio)
    law(failed(), expects: after_save(true, :error) == :idle)
    law(edited(), expects: after_save(true, :dirty) == :idle)
    law(withdrawn(result), expects: after_save(false, result) == :idle)
  end

  # The user can leave a native prompt unanswered or grant access after cancellation.
  def after_microphone(requested, decision) do
    cond do
      requested and decision == :allow -> :connect
      requested and decision == :waiting -> :cancel
      true -> :idle
    end
  end

  laws "permission belongs to the pending attempt" do
    law(granted(), expects: after_microphone(true, :allow) == :connect)
    law(pending(), expects: after_microphone(true, :waiting) == :cancel)
    law(denied(), expects: after_microphone(true, :block) == :idle)
    law(late(decision), expects: after_microphone(false, decision) == :idle)
  end

  laws "only the visible connected dialer accepts keypad input" do
    law(live(blocked), expects: controls(:dialer, :active, true, blocked) == :keypad)
    law(editor(phase), expects: controls(:editor, phase, true, false) == :hidden)
    law(first(), expects: controls(:dialer, :ready, false, false) == :start)
    law(previous(), expects: controls(:dialer, :ready, true, false) == :start)
    law(saving(), expects: controls(:dialer, :saving, true, false) == :disabled)
    law(prompt(), expects: controls(:dialer, :request_audio, true, false) == :cancel)
    law(connecting(), expects: controls(:dialer, :connecting, true, false) == :cancel)
    law(stopping(), expects: controls(:dialer, :ending, true, false) == :disabled)
    law(ended(), expects: controls(:dialer, :ended, true, false) == :start)
    law(blocked(), expects: controls(:dialer, :ready, true, true) == :disabled)
  end
end
