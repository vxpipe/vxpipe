defmodule Vxpipe.CallEngine.Speech.STTOfferingLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.CallEngine.Speech.STTOfferings

  @moduletag :laws

  laws "startup checks the resolved override as well as protocol support" do
    law(disabled(), expects: not STTOfferings.permitted_vad?(false, :forced, true))
    law(incompatible(), expects: not STTOfferings.permitted_vad?(true, :forced, false))
    law(direct(), expects: STTOfferings.permitted_vad?(true, :forced, true))
    law(fresh(), expects: STTOfferings.permitted_vad?(true, :independent_segments, false))
  end

  # These protocol boundary guarantees come from the declaration. Offline session
  # tests check the actual controls and whether subsequent segments are fresh.
  laws "cumulative streams need a real split before permitting local VAD" do
    law(forced(), expects: STTOfferings.safe_vad?(true, :forced, true))
    law(no_command(), expects: not STTOfferings.safe_vad?(true, :forced, false))
    law(unknown(), expects: not STTOfferings.safe_vad?(true, :unspecified, true))
    law(independent(), expects: STTOfferings.safe_vad?(true, :independent_segments, false))
    law(native(), expects: STTOfferings.safe_vad?(false, :forced, false))
  end
end
