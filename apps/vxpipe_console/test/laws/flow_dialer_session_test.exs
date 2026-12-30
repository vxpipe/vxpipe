defmodule Vxpipe.Console.FlowDialerSessionLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  @moduletag :laws

  # Inputs model a current, usable reservation, the connected local peer
  # and a matching post-connect status carrying the menu activation.
  def controls(live, connected, current, _bot_ready), do: live and connected and current

  laws "only a current caller attachment can activate a menu" do
    law(stopped(peer, binding, ready), expects: not controls(false, peer, binding, ready))
    law(offline(binding, ready), expects: not controls(true, false, binding, ready))
    law(stale(ready), expects: not controls(true, true, false, ready))
    law(entry(), expects: controls(true, true, true, false))
    law(assistant(), expects: controls(true, true, true, true))
  end

  # Model the alert only. A local hangup closes the peer immediately, so the
  # server may observe disconnection before the HTTP request. The inspection
  # always retains the server's own terminal reason.
  def notice(hangup, reason),
    do: if(reason == :disconnected and hangup == true, do: nil, else: reason)

  laws "only the expected disconnect on End call suppresses the warning" do
    law(local_stop(), expects: notice(true, :disconnected) == nil)
    law(peer_loss(), expects: notice(false, :disconnected) == :disconnected)
    law(limit(hangup), expects: notice(hangup, :limit) == :limit)
    law(unconfirmed(), expects: notice(true, :hangup_unconfirmed) == :hangup_unconfirmed)
  end

  # can_edit is a hint from Console. Server authorization remains mandatory
  # for every action and is exercised separately against a database session.
  def may_start(grant, read_only, pending), do: grant == true and not read_only and not pending

  laws "only a writable idle editor enables Start" do
    law(reader(read_only, pending), expects: not may_start(false, read_only, pending))
    law(unknown(read_only, pending), expects: not may_start(nil, read_only, pending))
    law(historical(pending), expects: not may_start(true, true, pending))
    law(running(), expects: not may_start(true, false, true))
    law(editor(), expects: may_start(true, false, false))
  end

  def departure(live, unsaved, own_save) do
    cond do
      own_save -> :preserve
      live -> :confirm_end
      unsaved -> :confirm_discard
      true -> :leave
    end
  end

  laws "replacing /new preserves a test, genuine departure requires confirmation" do
    law(replace(live, unsaved), expects: departure(live, unsaved, true) == :preserve)
    law(in_call(unsaved), expects: departure(true, unsaved, false) == :confirm_end)
    law(changes(), expects: departure(false, true, false) == :confirm_discard)
    law(idle(), expects: departure(false, false, false) == :leave)
  end

  def review(authorized, departed, attached) do
    cond do
      not authorized or departed -> :discard
      attached -> :replace
      true -> :previous
    end
  end

  laws "a failed start cannot replace the last permitted result" do
    law(revoked(leaving, started), expects: review(false, leaving, started) == :discard)
    law(left(started), expects: review(true, true, started) == :discard)
    law(pending(), expects: review(true, false, false) == :previous)
    law(started(), expects: review(true, false, true) == :replace)
  end
end
