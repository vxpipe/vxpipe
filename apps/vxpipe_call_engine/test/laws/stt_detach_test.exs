defmodule Vxpipe.CallEngine.STTDetachTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.CallEngine.Capability.SpeechToText.Usage

  @moduletag :laws

  # Given an acknowledged session, the same owner decision applies before
  # unbinding or closing the archive. Room tests verify the ordering and count.
  laws "only a settled turn can close successfully on detach or hangup" do
    law(settled(), expects: Usage.detach_outcome(false, true, false) == :succeeded)
    law(unused(), expects: Usage.detach_outcome(false, false, false) == :cancelled)
    law(first_partial(), expects: Usage.detach_outcome(false, false, true) == :cancelled)
    law(next_partial(), expects: Usage.detach_outcome(false, true, true) == :cancelled)
    law(failed(done, open), expects: Usage.detach_outcome(true, done, open) == :failed)
    law(failed_after_turn(), expects: Usage.detach_outcome(true, true, false) == :failed)
  end
end
