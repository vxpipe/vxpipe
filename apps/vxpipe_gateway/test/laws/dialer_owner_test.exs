defmodule Vxpipe.Gateway.DialerOwnerLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Gateway.Dialer
  alias Vxpipe.Gateway.Dialer.{Callback, MediaCleanup}
  @moduletag :laws

  # On the original node the session registers before issuing a grant and
  # the transport registers before it can bind. Each key lasts until DOWN.
  laws "a lost owner cannot release a slot with local cleanup outstanding" do
    law(room(), expects: MediaCleanup.outcome(:pending, true, true) == :pending)
    law(session(), expects: MediaCleanup.outcome(:retired, false, true) == :pending)
    law(transport(), expects: MediaCleanup.outcome(:retired, true, false) == :pending)
    law(finished(), expects: MediaCleanup.outcome(:retired, true, true) == :retired)
  end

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

    law(stopping_callback(),
      expects: not Callback.callback_target?(:stopping, :flow_editor_dialer, true)
    )

    law(ended_callback(),
      expects: not Callback.callback_target?(:ended, :flow_editor_dialer, true)
    )
  end

  # The room monitor has confirmed termination. Preserve the supported
  # shutdown reasons without exposing arbitrary provider details.
  laws "a menu timeout is distinct from transport failure and duration limits" do
    law(entry(), expects: Dialer.Owner.shutdown_reason(:no_key_pressed) == :no_key_pressed)
    law(duration(), expects: Dialer.Owner.shutdown_reason(:maximum_duration_reached) == :limit)

    law(media(),
      expects: Dialer.Owner.shutdown_reason(:startup_readiness_timeout) == :connection_timeout
    )

    law(other(), expects: Dialer.Owner.shutdown_reason(:other_reason) == :remote_ended)
  end
end
