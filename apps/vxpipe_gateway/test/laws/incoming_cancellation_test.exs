defmodule Vxpipe.Gateway.Telephony.IncomingCancellationLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Gateway.Telephony.IncomingCancellation
  @moduletag :laws

  # Integers stand for distinct room incarnations under one leg's immutable
  # admission token. Only a successful cancellation records an incarnation.
  laws "a queued hangup cannot repeat a successful admission cancellation" do
    law(pending(), expects: IncomingCancellation.required?(1, nil, false, :carrier_ended))
    law(cancelled(), expects: not IncomingCancellation.required?(1, 1, false, :carrier_ended))
    law(other_room(), expects: IncomingCancellation.required?(2, 1, false, :carrier_ended))
    law(closed(), expects: not IncomingCancellation.required?(1, nil, true, :carrier_ended))
    law(retry_cleanup(), expects: IncomingCancellation.required?(1, nil, true, :room_ended))
    law(completed_cleanup(), expects: not IncomingCancellation.required?(1, 1, true, :room_ended))
    law(unbound(), expects: not IncomingCancellation.required?(nil, 1, false, :carrier_ended))
  end
end
