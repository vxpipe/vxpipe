defmodule Vxpipe.Gateway.DialerSessionLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Gateway.Session
  @moduletag :laws

  # Timer and monitor signals can be queued behind the caller. Recheck
  # both conditions when binding the transport after offer negotiation.
  laws "a private offer requires a living owner and unexpired grant" do
    law(valid(), expects: Session.grant_current?(true, true))
    law(expired(), expects: not Session.grant_current?(false, true))
    law(orphan(), expects: not Session.grant_current?(true, false))
    law(both(), expects: not Session.grant_current?(false, false))
  end
end
