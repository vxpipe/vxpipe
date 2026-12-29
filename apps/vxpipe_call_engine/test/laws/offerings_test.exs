defmodule Vxpipe.CallEngine.Speech.OfferingLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.Speech.{Offerings, Recognition}

  @moduletag :laws

  # Tags stand for the exact public binaries after decoding, before credential lookup.
  laws "only a complete speech key selects an offering" do
    law(exact(), expects: Offerings.same_key?({:stt, :host, :id}, {:stt, :host, :id}))
    law(kind(), expects: not Offerings.same_key?({:stt, :host, :id}, {:tts, :host, :id}))
    law(host(), expects: not Offerings.same_key?({:stt, :host, :id}, {:stt, :other, :id}))
    law(model(), expects: not Offerings.same_key?({:stt, :host, :id}, {:stt, :host, :next}))
  end

  laws "a recognizer may narrow but never restore prohibited local VAD" do
    law(enabled(), expects: Recognition.permits_vad?(true, true))
    law(restricted(), expects: Recognition.permits_vad?(true, false))
    law(disabled(), expects: Recognition.permits_vad?(false, false))
    law(widened(), expects: not Recognition.permits_vad?(false, true))
  end
end
