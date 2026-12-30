defmodule Vxpipe.Calls.Dialer.SweeperLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Calls.Dialer.Sweeper
  @moduletag :laws

  # The worker compares the oldest remaining deadline even on a full batch.
  laws "each distinct overdue backlog triggers one warning" do
    law(first(), expects: Sweeper.alert?(true, false))
    law(continuing(), expects: not Sweeper.alert?(true, true))
    law(current(warned), expects: not Sweeper.alert?(false, warned))
  end
end
