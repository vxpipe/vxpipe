defmodule Vxpipe.Calls.PublishedFlowLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Calls.PublishedFlow

  @moduletag :laws

  # The repository supplies the exact tenant and Flow under its publish lock.
  laws "a published admission requires the selected revision and publication version" do
    law(current(), expects: PublishedFlow.current?(3, 5, 3, 5))
    law(republished(), expects: not PublishedFlow.current?(3, 5, 3, 6))
    law(other_revision(), expects: not PublishedFlow.current?(4, 5, 3, 5))
    law(absent(), expects: not PublishedFlow.current?(3, nil, 3, nil))
    law(zero(), expects: not PublishedFlow.current?(3, 0, 3, 0))
  end
end
