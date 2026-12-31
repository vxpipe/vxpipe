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
end
