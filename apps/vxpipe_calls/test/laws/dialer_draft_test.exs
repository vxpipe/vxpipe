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

  # The compiler validates sources separately. A change to the server's writer
  # setting invalidates the plan even if the draft's revision did not move.
  laws "a private plan uses the current server policy at the final check" do
    law(legacy(), expects: SavedDraft.matches?(:legacy, nil))
    law(selected(), expects: SavedDraft.matches?(:selected, :selected))
    law(enabled(), expects: not SavedDraft.matches?(:selected, nil))
    law(rollback(), expects: not SavedDraft.matches?(:legacy, :selected))
    law(unknown(), expects: not SavedDraft.matches?(:unknown, nil))
  end
end
