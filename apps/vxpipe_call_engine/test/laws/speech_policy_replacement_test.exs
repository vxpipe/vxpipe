defmodule Vxpipe.CallEngine.SpeechPolicyReplacementTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.Capability.SpeechToText.PolicyPreparation
  @moduletag :laws

  # Only an installed allocation can be paused and restored. Room tests cover
  # shutdown acknowledgement, held input and provider readiness on recovery.
  laws "only a live replacement needs a pause during policy preparation" do
    law(replace(), expects: PolicyPreparation.pause_required?(:replace, true))
    law(private(), expects: not PolicyPreparation.pause_required?(:replace, false))
    law(retain(), expects: not PolicyPreparation.pause_required?(:retain, true))
    law(deny(), expects: not PolicyPreparation.pause_required?(:disable, true))
  end
end
