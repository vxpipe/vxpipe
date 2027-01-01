defmodule Vxpipe.Persistence.UsageStoreLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Persistence.UsageStore

  @moduletag :laws

  # The call row is locked and the amount changeset is valid. PostgreSQL tests
  # check identity matching, row changes, and isolation between calls.
  laws "applying settled usage preserves unchanged amounts and repairs missing ones" do
    law(replay(), expects: UsageStore.amount_write(true, false) == :keep)
    law(correction(), expects: UsageStore.amount_write(true, true) == :update)
    law(missing(), expects: UsageStore.amount_write(false, true) == :insert)
  end
end
