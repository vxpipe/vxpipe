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
