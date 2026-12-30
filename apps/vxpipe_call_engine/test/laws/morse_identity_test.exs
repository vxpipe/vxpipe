defmodule Vxpipe.CallEngine.Flow.MorseIdentityLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  @moduletag :laws

  # Inputs are the provider string and the owning capability after field decoding.
  laws "only a local Morse speech selection can use the released short name" do
    law(stt(),
      expects: CapabilitySelection.current_provider(:speech_to_text, "morse") == "morse_code"
    )

    law(tts(),
      expects: CapabilitySelection.current_provider(:text_to_speech, "morse") == "morse_code"
    )

    law(sts(),
      expects: CapabilitySelection.current_provider(:speech_to_speech, "morse") == "morse_code"
    )

    law(llm(), expects: CapabilitySelection.current_provider(:llm, "morse") == "morse")

    law(hosted(),
      expects:
        CapabilitySelection.current_provider(:speech_to_text, "morse_code_api") ==
          "morse_code_api"
    )

    law(unknown(),
      expects: CapabilitySelection.current_provider(:speech_to_text, "morsecode") == "morsecode"
    )
  end

  laws "the local provider retains its original spelling in stable call identities" do
    law(stt_pin(),
      expects: CapabilitySelection.stored_provider(:speech_to_text, "morse_code") == "morse"
    )

    law(tts_pin(),
      expects: CapabilitySelection.stored_provider(:text_to_speech, "morse_code") == "morse"
    )

    law(sts_pin(),
      expects: CapabilitySelection.stored_provider(:speech_to_speech, "morse_code") == "morse"
    )

    law(remote_pin(),
      expects:
        CapabilitySelection.stored_provider(:speech_to_text, "morse_code_api") == "morse_code_api"
    )
  end
end
