defmodule Vxpipe.Providers.AudioInputLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Providers.ElevenLabs.STTProtocol
  alias Vxpipe.Providers.Google.LiveAudio

  @moduletag :laws

  # Inputs are complete PCM chunks. ExUnit covers the byte limit, Scribe
  # segmentation, renewal ordering and the number of encoder calls per send.
  laws "Scribe and Gemini require complete 16-bit samples before dispatch" do
    law(scribe_sample(), expects: STTProtocol.valid_audio?(<<1, 0>>))
    law(scribe_empty(), expects: not STTProtocol.valid_audio?(<<>>))
    law(scribe_partial(), expects: not STTProtocol.valid_audio?(<<1, 0, 2>>))
    law(scribe_type(), expects: not STTProtocol.valid_audio?(nil))

    law(gemini_sample(), expects: LiveAudio.validate_audio(<<1, 0>>) == :ok)
    law(gemini_empty(), expects: LiveAudio.validate_audio(<<>>) == {:error, :invalid_audio})

    law(gemini_partial(),
      expects: LiveAudio.validate_audio(<<1, 0, 2>>) == {:error, :invalid_audio}
    )

    law(gemini_type(), expects: LiveAudio.validate_audio(nil) == {:error, :invalid_audio})
  end
end
