defmodule Vxpipe.Calls.BillingCandidatesLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.Calls.BillingCandidates

  @moduletag :laws

  # Equal timestamps. The projection identifies session terminals at runtime.
  laws "a session terminal outranks sequenced and unsequenced evidence" do
    law(terminal(), expects: BillingCandidates.tie_breaker(true, nil) == {1, -1})
    law(unsequenced(), expects: BillingCandidates.tie_breaker(false, nil) == {0, -1})
    law(sequenced(), expects: BillingCandidates.tie_breaker(false, 42) == {0, 42})
  end
end
