defmodule Vxpipe.Gateway.DialerStaffLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.Gateway.Dialer.Staff
  @moduletag :laws
  # The operation has been consumed and the carrier resolved. Check again
  # on the transport worker because the supervisor may have delayed it.
  laws "a queued dial must still have a live private room and meter" do
    law(valid(), expects: Staff.dispatch?(true, true, true))
    law(expired(), expects: not Staff.dispatch?(false, true, true))
    law(orphan(), expects: not Staff.dispatch?(true, false, true))
    law(unmetered(), expects: not Staff.dispatch?(true, true, false))
  end
end
