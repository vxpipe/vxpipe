defmodule Vxpipe.CallEngine.STTRecoveryTelemetryLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.CallEngine.Capability.SpeechToText

  @moduletag :laws

  # Runtime tests cover session matching and represent a healthy stall with a turn reference.
  laws "only provider faults warrant failure telemetry" do
    law(disconnect(), expects: SpeechToText.provider_failure?(:provider_failed))
    law(invalid(), expects: SpeechToText.provider_failure?(:invalid_provider_message))
    law(turn(), expects: not SpeechToText.provider_failure?(:turn_reference))
  end
end
