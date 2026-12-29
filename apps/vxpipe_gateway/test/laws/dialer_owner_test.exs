defmodule Vxpipe.Gateway.DialerOwnerLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Gateway.Dialer
  @moduletag :laws

  # Before scheduling an owner cleanup, liveness uses both original
  # deadlines. The owner checks the current row on delivery as well.
  laws "only stopping or expired reservations enter cleanup" do
    law(stopping(), expects: Dialer.recoverable?(:stopping, true))
    law(expired(), expects: Dialer.recoverable?(:active, false))
    law(lost(), expects: Dialer.recoverable?(:starting, false))
    law(pending(), expects: not Dialer.recoverable?(:starting, true))
    law(connected(), expects: not Dialer.recoverable?(:active, true))
    law(ended(), expects: not Dialer.recoverable?(:ended, false))
    law(unclaimed(), expects: not Dialer.recoverable?(:prepared, false))
  end
end
