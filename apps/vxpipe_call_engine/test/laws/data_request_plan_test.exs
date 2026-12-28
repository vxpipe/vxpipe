defmodule Vxpipe.CallEngine.DataRequest.PlanLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.CallEngine.DataRequest.Plan
  @moduletag :laws
  # Model the presence of validated resolved selections, after inheritance.
  laws "a requester needs exactly one complete voice path" do
    law(llm(), expects: Plan.voice?(:llm_tts, true, true, false))
    law(no_model(), expects: not Plan.voice?(:llm_tts, false, true, false))
    law(no_voice(), expects: not Plan.voice?(:llm_tts, true, false, false))
    law(native(), expects: Plan.voice?(:native_speech, false, false, true))
    law(no_native(), expects: not Plan.voice?(:native_speech, false, false, false))
    law(assisted(), expects: Plan.voice?(:speech_with_llm, true, false, true))
    law(missing_llm(), expects: not Plan.voice?(:speech_with_llm, false, false, true))
    law(extra_voice(), expects: not Plan.voice?(:speech_with_llm, true, true, true))
    law(mixed(), expects: not Plan.voice?(:native_speech, true, true, true))
  end

  laws "a requester needs a model that can receive private notices" do
    law(duplex(),
      expects:
        not Vxpipe.CallEngine.Flow.DataRequest.accepts_notices?("google", "gemini-live-duplex-1")
    )

    law(turn_based(),
      expects: Vxpipe.CallEngine.Flow.DataRequest.accepts_notices?("google", "gemini-live-1")
    )
  end

  # Publication lookup supplies an integer version distinct from the draft revision.
  laws "only published revisions have authority" do
    law(unpublished(), expects: not Plan.positive?(0))
    law(unknown(), expects: not Plan.positive?(nil))
    law(first(), expects: Plan.positive?(1))
  end
end
