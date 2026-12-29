defmodule Vxpipe.CallEngine.Speech.STTOfferingLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.CallEngine.Speech.{DiagnosticSubscription, STTOfferings}

  @moduletag :laws

  # Runtime tests establish allocation ownership, generation, handoff closure and readiness.
  laws "only a current opted-in recognizer receives a diagnostic handoff" do
    law(observe(), expects: DiagnosticSubscription.action(:observer, true, true) == :forward)
    law(profile(), expects: DiagnosticSubscription.action(:profile, true, true) == :forward)

    law(unsupported(),
      expects: DiagnosticSubscription.action(:profile, true, false) == :unsupported
    )

    law(silent(), expects: DiagnosticSubscription.action(:observer, true, false) == :ignore)
    law(retired(), expects: DiagnosticSubscription.action(:observer, false, true) == :ignore)
    law(stale(), expects: DiagnosticSubscription.action(:profile, false, true) == :ignore)
    law(no_reply(), expects: DiagnosticSubscription.action(:profile, false, false) == :ignore)
  end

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
