defmodule Vxpipe.Calls.Dialer.DraftLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.Calls.Dialer.Draft

  @moduletag :laws
  # The repository reads immutable revisions scoped to the requested flow and tenant.
  laws "dialer admission requires the clean head and matching saved revision" do
    law(current(), expects: Draft.current?(2, 2, 3, true))
    law(dirty(), expects: not Draft.current?(2, 2, 3, false))
    law(stale(), expects: not Draft.current?(1, 1, 3, true))
    law(other(), expects: not Draft.current?(2, 1, 3, true))
  end
end
