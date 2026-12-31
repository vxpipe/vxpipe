defmodule Vxpipe.CallEngine.SubmittedSamplesLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.Usage.SpeechToTextSession

  @moduletag :laws

  # Delivery counts only acknowledged mono samples. Provider windows are separate observations.
  laws "only positive acknowledgements can advance an open clip's sample count" do
    law(first(), expects: SpeechToTextSession.submitted_total(false, 0, 320) == 320)
    law(tail(), expects: SpeechToTextSession.submitted_total(false, 320, 323) == 323)
    law(retry(), expects: SpeechToTextSession.submitted_total(false, 320, 320) == 320)
    law(stale(), expects: SpeechToTextSession.submitted_total(false, 320, 160) == 320)
    law(zero(), expects: SpeechToTextSession.submitted_total(false, 320, 0) == 320)
    law(invalid(), expects: SpeechToTextSession.submitted_total(false, 320, -1) == 320)
    law(late(), expects: SpeechToTextSession.submitted_total(true, 320, 323) == 320)
  end
end
