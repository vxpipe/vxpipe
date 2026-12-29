defmodule Vxpipe.Calls.DialerTransferLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.Calls.Dialer.Transfers
  @moduletag :laws
  # The engine resolved the number from the approved service inventory.
  # Even if it hands us the simulated inbound identity, it cannot be used.
  laws "only an authorized private transfer can spend its dispatch" do
    law(valid(), expects: Transfers.allowed?(:transfer, true, "+15551112222"))
    law(initial(), expects: not Transfers.allowed?(:initial, true, "+15551112222"))
    law(other_run(), expects: not Transfers.allowed?(:transfer, false, "+15551112222"))
    law(simulated(), expects: not Transfers.allowed?(:transfer, true, "+1234567890"))
  end
end
