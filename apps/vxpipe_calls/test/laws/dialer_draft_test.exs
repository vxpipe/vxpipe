defmodule Vxpipe.Calls.Dialer.DraftLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.Calls.Dialer.Draft
  alias Vxpipe.Calls.SavedDraft

  @moduletag :laws
  # The repository reads immutable revisions scoped to the requested flow and tenant.
  laws "dialer admission requires the clean head and matching saved revision" do
    law(current(), expects: Draft.current?(2, 2, 3, true))
    law(dirty(), expects: not Draft.current?(2, 2, 3, false))
    law(stale(), expects: not Draft.current?(1, 1, 3, true))
    law(other(), expects: not Draft.current?(2, 1, 3, true))
  end

  # Source validity is checked by the compiler. The final read supplies the
  # latest tenant timezone, which can change without a new draft revision.
  laws "a private plan needs the selected policy and current tenant timezone" do
    law(selected(), expects: SavedDraft.matches?(:selected, :selected, "UTC", "UTC"))
    law(legacy(), expects: not SavedDraft.matches?(:selected, nil, "UTC", "UTC"))

    law(stale_zone(),
      expects: not SavedDraft.matches?(:selected, :selected, "UTC", "Asia/Kolkata")
    )
  end
end
