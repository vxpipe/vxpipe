defmodule Vxpipe.CallEngine.STTRecoveryTelemetryLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.CallEngine.Capability.SpeechToText
  alias Vxpipe.CallEngine.RoomAuthority.{CallerSpeechRecovery, STSSourceCutover}

  alias Vxpipe.CallEngine.Media.Ingress.Overflow

  @moduletag :laws

  # Runtime tests cover session matching and represent a healthy stall with a turn reference.
  laws "only provider faults warrant failure telemetry" do
    law(disconnect(), expects: SpeechToText.provider_failure?(:provider_failed))
    law(invalid(), expects: SpeechToText.provider_failure?(:invalid_provider_message))
    law(turn(), expects: not SpeechToText.provider_failure?(:turn_reference))
  end

  # The room checks the token, participant and recovery phase before
  # classifying a hold. A separate transfer owns its own timeout.
  laws "only a recovery's own hold keeps its deadline active" do
    law(open_source(), expects: CallerSpeechRecovery.deadline_active?(true, false))
    law(rebinding(), expects: CallerSpeechRecovery.deadline_active?(false, true))
    law(other_hold(), expects: not CallerSpeechRecovery.deadline_active?(false, false))
  end

  # Distinct positive numbers model generation references. Runtime tests
  # additionally exercise clearing the binding and rejecting a stale policy.
  laws "only the bound stream admits audio across policy changes" do
    law(matched(), expects: Overflow.current?(1, 2, 1, 2))
    law(old_generation(), expects: not Overflow.current?(1, 2, 3, 2))
    law(old_policy(), expects: not Overflow.current?(1, 2, 1, 4))
  end

  # The worker rechecks exact identities and the room phase owns the budget.
  # The hold count is taken from the room both before arm and on final admission.
  laws "a held source needs successful closure and an unopposed release request" do
    law(release(), expects: STSSourceCutover.release_allowed?(0, true, true))
    law(another_hold(), expects: not STSSourceCutover.release_allowed?(1, true, true))
    law(not_requested(), expects: not STSSourceCutover.release_allowed?(0, false, true))
    law(failed_close(), expects: not STSSourceCutover.release_allowed?(0, true, false))
  end
end
