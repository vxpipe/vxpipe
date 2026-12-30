defmodule Vxpipe.CallEngine.STTRecoveryTelemetryLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.CallEngine.Capability.SpeechToText
  alias Vxpipe.CallEngine.RoomAuthority.{CallerSpeechRecovery, STSSourceCutover}

  alias Vxpipe.CallEngine.RoomAuthority.STSSourceCutover.{NativeInput, RetainedInput}
  alias Vxpipe.CallEngine.Media.Ingress.Overflow
  alias Vxpipe.CallEngine.Readiness.ReportingInput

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

  # The room tests cover exact descriptor and connection identity, prepared
  # replacements, and handoff lease expiry. No failed resource may be waived.
  laws "only a live optional reporter or its explicit gap can be excluded from a handoff wait" do
    law(active(), expects: ReportingInput.optional?(:ready, :ready, :active))
    law(retired(), expects: ReportingInput.optional?(:preparing, :preparing, :gap))
    law(retired_after_input_check(), expects: ReportingInput.optional?(:preparing, :ready, :gap))
    law(private_start(), expects: not ReportingInput.optional?(:preparing, :preparing, :required))
    law(control(), expects: not ReportingInput.optional?(:ready, :ready, :required))
    law(format_error(), expects: not ReportingInput.optional?(:ready, :failed, :active))
  end

  # The worker rechecks exact identities and the room phase owns the budget.
  # The hold count is taken from the room both before arm and on final admission.
  laws "a held source needs successful closure and an unopposed release request" do
    law(release(), expects: STSSourceCutover.release_allowed?(0, true, true))
    law(another_hold(), expects: not STSSourceCutover.release_allowed?(1, true, true))
    law(not_requested(), expects: not STSSourceCutover.release_allowed?(0, false, true))
    law(failed_close(), expects: not STSSourceCutover.release_allowed?(0, true, false))
  end

  # The room checks identity, generation and all three intervals to compute
  # recognition readiness. These laws model the decision after that check.
  laws "only a released source can arm or start the recognizer deadline" do
    law(handoff_waiting(), expects: STSSourceCutover.after_hold(false, false, true) == :hold)
    law(still_held(), expects: STSSourceCutover.after_hold(false, true, true) == :hold)
    law(stale_binding(), expects: STSSourceCutover.after_hold(true, false, true) == :wait_for_stt)

    law(both_starting(),
      expects: STSSourceCutover.after_hold(true, false, false) == :wait_for_stt
    )

    law(wait_for_agent(),
      expects: STSSourceCutover.after_hold(true, true, false) == :wait_for_sts
    )

    law(current(), expects: STSSourceCutover.after_hold(true, true, true) == :arm)
  end

  # These checks model the wait before a requested recognizer attaches.
  # No recognition demand still requires the retained physical input.
  laws "a retained microphone waits for its replacement even without transcription" do
    law(retained(), expects: NativeInput.wait_for_input?(true, false, true))
    law(required(), expects: NativeInput.wait_for_input?(true, true, false))
    law(undemanded(), expects: not NativeInput.wait_for_input?(true, false, false))
    law(unselected(), expects: not NativeInput.wait_for_input?(false, true, true))
  end

  # Availability is only the first gate. The room must then verify the
  # controlled connection, attachment, recognizer and active recipient.
  laws "only a settled transfer may reuse the caller without the speech agent" do
    law(retiring(), expects: RetainedInput.available?(true, true, true))
    law(recovering(), expects: not RetainedInput.available?(true, false, true))
    law(in_entry(), expects: not RetainedInput.available?(true, true, false))
    law(still_active(), expects: not RetainedInput.available?(false, true, true))
  end
end
