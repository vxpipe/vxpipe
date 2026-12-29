defmodule Vxpipe.Gateway.DialerMediaLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Gateway.Dialer.Media
  @moduletag :laws

  # Distinct natural numbers model opaque connection IDs and process identities.
  # The owner checks the session proof before accepting a transport event.
  laws "only the bound peer may change a live run" do
    law(first(), expects: Media.signal?(true, 1, 1, nil, 7))
    law(same(), expects: Media.signal?(true, 1, 1, 7, 7))
    law(wrong_connection(), expects: not Media.signal?(true, 1, 2, nil, 7))
    law(replaced_peer(), expects: not Media.signal?(true, 1, 1, 7, 8))
    law(terminal(), expects: not Media.signal?(false, 1, 1, 7, 7))
  end
end
