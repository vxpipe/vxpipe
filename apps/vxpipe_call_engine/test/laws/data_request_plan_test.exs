defmodule Vxpipe.CallEngine.DataRequest.PlanLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.CallEngine.DataRequest.Plan
  alias Vxpipe.CallEngine.Speech.TwoWay.Profile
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

  # Installed and alternate sessions supply their own verified profile at runtime.
  laws "private notices and audio-only openings are independent permissions" do
    law(continuous(), expects: not Profile.supports?(%{private_notices?: false}, :private_notice))
    law(turn_based(), expects: Profile.supports?(%{private_notices?: true}, :private_notice))

    law(no_implied_notice(),
      expects: not Profile.supports?(%{audio_only_opening?: true}, :private_notice)
    )

    law(completed_audio(),
      expects: Profile.supports?(%{audio_only_opening?: true}, :audio_only_opening)
    )

    law(text_required(),
      expects: not Profile.supports?(%{audio_only_opening?: false}, :audio_only_opening)
    )

    law(no_implied_opening(),
      expects: not Profile.supports?(%{private_notices?: true}, :audio_only_opening)
    )
  end

  # Origin is assigned after the saved revision has passed editor authorization.
  laws "only a dialer can send the exact saved revision in a draft binding" do
    law(admitted(), expects: Plan.draft?(true, 2, 2))
    law(ordinary(), expects: not Plan.draft?(false, 2, 2))
    law(different(), expects: not Plan.draft?(true, 2, 1))
    law(missing(), expects: not Plan.draft?(true, 0, 0))
  end

  # Publication lookup supplies an integer version distinct from the draft revision.
  laws "a normal publication must have a positive version" do
    law(unpublished(), expects: not Plan.positive?(0))
    law(unknown(), expects: not Plan.positive?(nil))
    law(first(), expects: Plan.positive?(1))
  end
end
