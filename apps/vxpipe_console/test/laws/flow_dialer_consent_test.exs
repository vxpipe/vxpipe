defmodule Vxpipe.Console.FlowDialerConsentLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  @moduletag :laws

  # Each decision concerns a single call request. Departure, dismissal,
  # a blocking issue or a different edit version withdraws the request.
  def next(false, _, _), do: :stop
  def next(_, :pending, _), do: :wait
  def next(_, :failed, _), do: :stop
  def next(_, :saved, _), do: :prepare
  def next(_, :dirty, :requested), do: :confirm
  def next(_, :dirty, :confirmed), do: :save
  def next(_, :dirty, :submitted), do: :stop

  laws "only a confirmed edit may be saved once before a call" do
    law(prompt(), expects: next(true, :dirty, :requested) == :confirm)
    law(save(), expects: next(true, :dirty, :confirmed) == :save)
    law(once(), expects: next(true, :dirty, :submitted) == :stop)
    law(wait(step), expects: next(true, :pending, step) == :wait)
    law(ready(step), expects: next(true, :saved, step) == :prepare)
    law(failed(step), expects: next(true, :failed, step) == :stop)
    law(withdrawn(state, step), expects: next(false, state, step) == :stop)
  end

  # The dialog precedes a call request. Only an explicit choice can reuse
  # an acknowledgment from a manual save of the same edit.
  def choice(true, :asking, _draft), do: :confirm
  def choice(true, :proceed, draft), do: next(true, draft, :confirmed)
  def choice(_, _, _), do: :stop

  laws "a manual save can finish while the operator is deciding" do
    law(still_asking(draft), expects: choice(true, :asking, draft) == :confirm)
    law(saved_while_open(), expects: choice(true, :asking, :saved) == :confirm)
    law(proceed(), expects: choice(true, :proceed, :saved) == :prepare)
    law(save_first(), expects: choice(true, :proceed, :dirty) == :save)
    law(cancel_choice(draft), expects: choice(true, :cancel, draft) == :stop)
    law(stale(answer, draft), expects: choice(false, answer, draft) == :stop)
  end

  # Model the focus owner after the prompt closes. The browser checks that
  # the selected target is mounted and can actually receive keyboard focus.
  def focus(:dialog, false), do: :controls
  def focus(:dialog, true), do: :button
  def focus(:controls, true), do: :button
  def focus(current, _), do: current

  laws "a delayed save returns focus only when it stayed with the caller controls" do
    law(cancel(), expects: focus(:dialog, true) == :button)
    law(waiting(), expects: focus(:dialog, false) == :controls)
    law(resumed(), expects: focus(focus(:dialog, false), true) == :button)
    law(moved(enabled), expects: focus(:editor, enabled) == :editor)
  end
end
