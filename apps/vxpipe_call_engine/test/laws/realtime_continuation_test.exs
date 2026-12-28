defmodule Vxpipe.CallEngine.RealtimeContinuationTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.Speech.Realtime.RealtimeInput
  @moduletag :laws

  # Inputs summarize a response with tool calls, after reference and ownership checks.
  laws "a tool round can have only one continuation owner" do
    law(fish(), expects: RealtimeInput.continuation(true, true, false, false) == :server)
    law(eleven(), expects: RealtimeInput.continuation(false, true, false, false) == :client)
    law(wait(), expects: RealtimeInput.continuation(true, true, true, false) == :none)
    law(generating(), expects: RealtimeInput.continuation(false, false, false, false) == :none)
    law(cancelled(), expects: RealtimeInput.continuation(true, true, false, true) == :none)
  end
end
