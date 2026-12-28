defmodule Vxpipe.CallEngine.RealtimeContinuationTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.Speech.Realtime.RealtimeInput
  alias Vxpipe.Providers.FishAudio.Realtime
  @moduletag :laws

  laws "a model-scoped Fish socket accepts an absent echo but rejects a conflict" do
    law(omitted(), expects: Realtime.selected_model?(:omitted))
    law(selected(), expects: Realtime.selected_model?("realtime-1-mini"))
    law(conflict(), expects: not Realtime.selected_model?("live-3"))
    law(invalid(), expects: not Realtime.selected_model?(nil))
  end

  # Inputs summarize a response with tool calls, after reference and ownership checks.
  laws "a tool round can have only one continuation owner" do
    law(fish(), expects: RealtimeInput.continuation(true, true, false, false) == :server)
    law(eleven(), expects: RealtimeInput.continuation(false, true, false, false) == :client)
    law(wait(), expects: RealtimeInput.continuation(true, true, true, false) == :none)
    law(generating(), expects: RealtimeInput.continuation(false, false, false, false) == :none)
    law(cancelled(), expects: RealtimeInput.continuation(true, true, false, true) == :none)
  end
end
