defmodule Vxpipe.CallEngine.GPTLiveInputClockTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Providers.OpenAI.GPTLiveInputClock
  @moduletag :laws

  # Timer identity fences stale sends. The session owns readiness, mute and close transitions.
  laws "only a live, unmuted session can fill a bounded input gap" do
    law(active(), expects: GPTLiveInputClock.fill_gap?(true, false, false, 20))
    law(detached(), expects: not GPTLiveInputClock.fill_gap?(false, false, false, 20))
    law(muted(), expects: not GPTLiveInputClock.fill_gap?(true, true, false, 20))
    law(closing(), expects: not GPTLiveInputClock.fill_gap?(true, false, true, 20))
    law(expired(), expects: not GPTLiveInputClock.fill_gap?(true, false, false, 0))
  end
end
