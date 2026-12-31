defmodule Vxpipe.CallEngine.Speech.ClipRecognitionLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.Speech.ClipRecognition
  @moduletag :laws

  # Inputs come from the trusted, effective offering. The runtime validates
  # its adapter, callback, configured format and language support separately.
  laws "a buffered recording needs explicit protocol support and a finite PCM path" do
    law(eligible(), expects: ClipRecognition.permits?(true, true, true))
    law(stream_only(), expects: not ClipRecognition.permits?(false, true, true))
    law(no_declaration(), expects: not ClipRecognition.permits?(nil, true, true))
    law(conversational(), expects: not ClipRecognition.permits?(true, false, true))
    law(encoded(), expects: not ClipRecognition.permits?(true, true, false))
  end

  # Startup has validated the adapter, credential and mono PCM format.
  # Readiness must still agree with the live provider and the room rate.
  @binding %ClipRecognition{
    provider: nil,
    private: [],
    descriptor: %{kind: :stt, finite_input?: true, format: %{sample_rate: 16_000}}
  }

  laws "a ready speech agent has exactly one source and an initialized clip path when needed" do
    law(native(), expects: ClipRecognition.ready?(true, nil, 16_000, false))
    law(played(), expects: ClipRecognition.ready?(false, @binding, 16_000, true))
    law(duplicate(), expects: not ClipRecognition.ready?(true, @binding, 16_000, true))
    law(missing(), expects: not ClipRecognition.ready?(false, nil, 16_000, true))
    law(no_workers(), expects: not ClipRecognition.ready?(false, @binding, 16_000, false))
    law(wrong_rate(), expects: not ClipRecognition.ready?(false, @binding, 48_000, true))
  end
end
