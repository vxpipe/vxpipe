defmodule Vxpipe.CallEngine.DialerInspectionLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.CallEngine.LiveInspection.Buffer
  @moduletag :laws
  # The room supplies the full identity and the buffer owns a one-shot handoff.
  laws "only the first matching private room gets the editor buffer" do
    law(fresh(), expects: Buffer.claimable?(true, false, true, true))
    law(ordinary(), expects: not Buffer.claimable?(false, false, true, true))
    law(reused(), expects: not Buffer.claimable?(true, true, true, true))
    law(expired(), expects: not Buffer.claimable?(true, false, false, true))
    law(substitute(), expects: not Buffer.claimable?(true, false, true, false))
  end
end
