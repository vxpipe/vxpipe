defmodule Vxpipe.Console.InterruptedSpeechTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Console.InterruptedSpeech
  @moduletag :laws

  # Identity, policy and the exact text prefix are tested at the presenter.
  laws "only a later correction can extend a playback fallback" do
    law(extension(), expects: InterruptedSpeech.extends?(3, 4, 5, 11))
    law(duplicate(), expects: not InterruptedSpeech.extends?(3, 4, 5, 5))
    law(regression(), expects: not InterruptedSpeech.extends?(3, 4, 5, 3))
    law(stale(), expects: not InterruptedSpeech.extends?(3, 2, 5, 11))
  end

  # Call inspection tests check identity, saving and policy before this ordering check.
  laws "only generated speech between the cut segment and receipt is queued" do
    law(earlier(), expects: not InterruptedSpeech.queued?(2, 1, 4))
    law(playing(), expects: not InterruptedSpeech.queued?(2, 2, 4))
    law(queued(), expects: InterruptedSpeech.queued?(2, 3, 4))
    law(later(), expects: not InterruptedSpeech.queued?(2, 5, 4))
  end
end
