defmodule Vxpipe.Persistence.UsageStoreLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Persistence.UsageStore

  @moduletag :laws

  # Identity validation and the call lock precede this decision. Integration
  # tests check attempt isolation, actual SQL reads and conditional writes.
  laws "only new evidence without a measurement can skip settlement" do
    law(new_evidence(), expects: UsageStore.settle?(:new, false) == false)
    law(new_measurement(), expects: UsageStore.settle?(:new, true) == true)
    law(retry_measurement(), expects: UsageStore.settle?(:retry, true) == true)
    law(retry_evidence(), expects: UsageStore.settle?(:retry, false) == true)
  end
end
