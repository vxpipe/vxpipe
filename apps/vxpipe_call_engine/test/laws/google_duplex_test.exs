defmodule Vxpipe.CallEngine.GoogleDuplexTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.Providers.Google.Duplex
  @moduletag :laws

  # Socket identity and matching the existing interaction are session responsibilities.
  laws "only a requested clean drain authorizes another socket" do
    law(requested(), expects: Duplex.reattach?(true, true))
    law(ambiguous(), expects: not Duplex.reattach?(true, false))
    law(unrequested(), expects: not Duplex.reattach?(false, true))
  end
end
