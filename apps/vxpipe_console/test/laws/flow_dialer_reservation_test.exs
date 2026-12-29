defmodule Vxpipe.Console.FlowDialerReservationLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  @moduletag :laws

  # Browser request model. A server lease is independently enforced. The
  # hard deadline never advances on status or renewal.
  def start_action(ended, sent, pending) do
    cond do
      ended -> :closed
      not sent -> :reserve
      pending -> :wait
      true -> :status
    end
  end

  laws "only the first click reserves a slot" do
    law(first(), expects: start_action(false, false, false) == :reserve)
    law(inflight(), expects: start_action(false, true, true) == :wait)
    law(lost(), expects: start_action(false, true, false) == :status)
    law(stopped(sent, pending), expects: start_action(true, sent, pending) == :closed)
  end

  def available(expired, leased, cancelling), do: not expired and leased and not cancelling

  laws "the browser cannot extend a deadline or resume a stopped caller" do
    law(hard(lease, stop), expects: not available(true, lease, stop))
    law(abandoned(stop), expects: not available(false, false, stop))
    law(withdrawn(), expects: not available(false, true, true))
    law(normal(), expects: available(false, true, false))
  end

  # Model the browser delay after a status reply, excluding network latency.
  # The shortest Entry interval is one second. A new menu activation never
  # changes the binding of an already submitted press.
  def next_status(connected, ready) do
    cond do
      not connected -> 300
      ready -> 1000
      true -> 200
    end
  end

  laws "startup refreshes within the shortest keypad interval" do
    law(entry(), expects: next_status(true, false) < 1000)
    law(active(), expects: next_status(true, true) == 1000)
    law(negotiating(ready), expects: next_status(false, ready) == 300)
  end
end
