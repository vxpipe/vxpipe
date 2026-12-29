defmodule Vxpipe.Calls.DialerCallbackLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.Calls.VariablePatches
  @moduletag :laws

  # Inputs compare the reauthenticated row with the local owner's identity.
  # The room additionally checks the exact live participant and activation.
  laws "a registered draft callback cannot be redirected" do
    law(current(), expects: VariablePatches.private_target?(true, true, true))
    law(host(), expects: not VariablePatches.private_target?(false, true, true))
    law(tenant(), expects: not VariablePatches.private_target?(true, false, true))
    law(other_run(), expects: not VariablePatches.private_target?(true, true, false))
  end
end
