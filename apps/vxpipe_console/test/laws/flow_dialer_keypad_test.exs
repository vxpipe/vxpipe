defmodule Vxpipe.Console.FlowDialerKeypadLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  @moduletag :laws

  # Model one command. The first send is serialized, subsequent requests
  # can read the original receipt only. Engine laws own the menu comparison.
  def next(cancelled, sent, pending, connected) do
    cond do
      cancelled -> :stop
      sent and pending -> :read
      sent or not connected -> :stop
      true -> :send
    end
  end

  laws "a missing or pending result permits a receipt read only" do
    law(initial(), expects: next(false, false, false, true) == :send)
    law(interrupted(), expects: next(false, false, false, false) == :stop)
    law(unconfirmed(path), expects: next(false, true, true, path) == :read)
    law(settled(path), expects: next(false, true, false, path) == :stop)
    law(terminal(sent, pending, path), expects: next(true, sent, pending, path) == :stop)
  end

  def outcome(same_menu, applied) do
    if same_menu, do: applied, else: :stale_activation
  end

  laws "a late key is visible as ignored independently of the action on the next menu" do
    law(stale(action), expects: outcome(false, action) == :stale_activation)
    law(current(), expects: outcome(true, :applied) == :applied)
  end

  def feedback(pending, exhausted) do
    if pending and exhausted, do: :unconfirmed, else: :reported
  end

  laws "a missing transfer completion eventually stops receipt queries" do
    law(bounded(), expects: feedback(true, true) == :unconfirmed)
    law(polling(), expects: feedback(true, false) == :reported)
    law(confirmed(limit), expects: feedback(false, limit) == :reported)
  end
end
