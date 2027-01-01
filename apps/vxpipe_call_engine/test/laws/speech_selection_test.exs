defmodule Vxpipe.CallEngine.SpeechSelectionTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.Speech.Models.GPTLive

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
    law(unlisted(), expects: is_nil(GPTLive.default_backend(:unknown)))
    law(original(), expects: GPTLive.default_backend(:live_1) == "gpt-5")
    law(first_revision(), expects: GPTLive.default_backend(:live_1_1) == "gpt-6-luna")
    law(current(), expects: GPTLive.default_backend(:live_1_2) == "gpt-6-luna")
  end

  alias Vxpipe.Providers.Google.{Speech, TTS}
  alias Vxpipe.CallEngine.Speech.Models.GeminiLive

  laws "new Google speech selections recommend Live 1 alone" do
    law(recommend(), expects: Speech.recommended?("gemini-live-1"))
    law(prior(), expects: not Speech.recommended?("gemini-3.8-live"))
    law(turn_based(), expects: not Speech.recommended?("gemini-4-live"))
    law(continuous(), expects: not Speech.recommended?("gemini-live-duplex-1"))
  end

  laws "new Google synthesis selections recommend only the full Flash model" do
    law(flash(), expects: TTS.recommended?("gemini-3.8-flash-tts"))
    law(lite(), expects: not TTS.recommended?("gemini-3.8-flash-lite-tts"))
    law(saved_preview(), expects: not TTS.recommended?("gemini-3.1-flash-tts-preview"))
    law(hosted(), expects: not TTS.recommended?("google/gemini-3.1-flash-tts-preview"))
  end

  laws "current Gemini models share the extended voice API across speech protocols" do
    law(original_catalog(), expects: not GeminiLive.extended_voices?(:live_3_8))
    law(four(), expects: GeminiLive.extended_voices?(:live_4))
    law(one(), expects: GeminiLive.extended_voices?(:live_1))
    law(duplex(), expects: GeminiLive.extended_voices?(:duplex_1))
  end
end
