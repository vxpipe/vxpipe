defmodule Vxpipe.Gateway.Telephony.IncomingCancellationLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Gateway.Telephony.Leg
  @moduletag :laws

  # Integers stand for distinct room incarnations under one leg's immutable
  # admission token. Only a successful cancellation records an incarnation.
  laws "a queued hangup cannot repeat a successful admission cancellation" do
    law(pending(), expects: Leg.cancellation_required?(1, nil, false))
    law(cancelled(), expects: not Leg.cancellation_required?(1, 1, false))
    law(other_room(), expects: Leg.cancellation_required?(2, 1, false))
    law(closed(), expects: not Leg.cancellation_required?(1, nil, true))
    law(unbound(), expects: not Leg.cancellation_required?(nil, 1, false))
  end
end
