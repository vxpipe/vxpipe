defmodule Vxpipe.Calls.Dialer.LifecycleLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.Calls.Dialer.Run
  @moduletag :laws
  # The store locks one tenant, editor and attempt. Database timestamps are exclusive.
  laws "only a current lease within the original lifetime permits work" do
    law(starting(), expects: Run.usable?(:starting, true, true))
    law(connected(), expects: Run.usable?(:active, true, true))
    law(cancelled(), expects: not Run.usable?(:stopping, true, true))
    law(ended(), expects: not Run.usable?(:ended, true, true))
    law(unclaimed(), expects: not Run.usable?(:prepared, true, true))
    law(expired(), expects: not Run.usable?(:active, true, false))
    law(abandoned(), expects: not Run.usable?(:active, false, true))
  end
end
