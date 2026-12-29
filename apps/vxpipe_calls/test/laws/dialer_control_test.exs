defmodule Vxpipe.Calls.DialerControlLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Calls.Dialer.Control
  @moduletag :laws

  # Assumes the current session/tenant check succeeded. Both the initial
  # preparation and delayed room opening must reject a stopped or stale run.
  laws "only the same live reservation can open a room" do
    law(fresh(), expects: Control.can_open?(:starting, true, true))
    law(cancelled(), expects: not Control.can_open?(:stopping, true, true))
    law(replayed(), expects: not Control.can_open?(:active, true, true))
    law(expired(), expects: not Control.can_open?(:starting, false, true))
    law(replaced(), expects: not Control.can_open?(:starting, true, false))
  end
end
