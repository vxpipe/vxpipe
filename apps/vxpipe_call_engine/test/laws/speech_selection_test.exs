defmodule Vxpipe.CallEngine.SpeechSelectionTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.Providers.OpenAI.GPTLive

  @moduletag :laws

  # Flow parsing supplies false for omitted input. These cases start at the compiled plan.
  laws "a compiled caller selection requires a boolean VAD setting" do
    law(transcript(),
      expects: CapabilitySelection.valid_vad?(%{kind: :speech_to_text, vad: false})
    )

    law(acoustic(), expects: CapabilitySelection.valid_vad?(%{kind: :speech_to_text, vad: true}))
    law(missing(), expects: not CapabilitySelection.valid_vad?(%{kind: :speech_to_text}))

    law(invalid(),
      expects: not CapabilitySelection.valid_vad?(%{kind: :speech_to_text, vad: nil})
    )

    law(other(), expects: not CapabilitySelection.valid_vad?(%{kind: :text_to_speech, vad: true}))
  end

  laws "a speech revision chooses its own delegated default" do
    law(original(), expects: GPTLive.default_backend("gpt-live-1") == "gpt-5")
    law(first_revision(), expects: GPTLive.default_backend("gpt-live-1.1") == "gpt-6-luna")
    law(current(), expects: GPTLive.default_backend("gpt-live-1.2") == "gpt-6-luna")
  end

  alias Vxpipe.Providers.Google.STS

  laws "new Google speech selections recommend Live 1 alone" do
    law(recommend(), expects: STS.recommended?("gemini-live-1"))
    law(prior(), expects: not STS.recommended?("gemini-3.8-live"))
    law(turn_based(), expects: not STS.recommended?("gemini-4-live"))
    law(continuous(), expects: not STS.recommended?("gemini-live-duplex-1"))
  end

  laws "current Gemini models share the extended voice API across speech protocols" do
    law(original_catalog(), expects: not STS.extended_voices?("gemini-3.8-live"))
    law(four(), expects: STS.extended_voices?("gemini-4-live"))
    law(one(), expects: STS.extended_voices?("gemini-live-1"))
    law(duplex(), expects: STS.extended_voices?("gemini-live-duplex-1"))
  end
end
