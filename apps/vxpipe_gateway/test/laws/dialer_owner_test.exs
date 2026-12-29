defmodule Vxpipe.Gateway.DialerOwnerLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Gateway.Dialer
  alias Vxpipe.Gateway.Dialer.Callback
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

  # The repository authenticates the destination before routing and once
  # again before delivery. Only the local, active owner supplies its pin.
  laws "a private callback cannot borrow a different call or a retired owner" do
    law(valid(), expects: Callback.callback_target?(:active, :flow_editor_dialer, true))
    law(misrouted(), expects: not Callback.callback_target?(:active, :flow_editor_dialer, false))
    law(public(), expects: not Callback.callback_target?(:active, :ordinary, true))
    law(stopping(), expects: not Callback.callback_target?(:stopping, :flow_editor_dialer, true))
    law(ended(), expects: not Callback.callback_target?(:ended, :flow_editor_dialer, true))
  end
end
