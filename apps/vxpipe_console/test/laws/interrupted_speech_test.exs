defmodule Vxpipe.Console.InterruptedSpeechTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Console.InterruptedSpeech
  @moduletag :laws

  # Call inspection tests check identity, saving and policy before this ordering check.
  laws "only generated speech between the cut segment and receipt is queued" do
    law(earlier(), expects: not InterruptedSpeech.queued?(2, 1, 4))
    law(playing(), expects: not InterruptedSpeech.queued?(2, 2, 4))
    law(queued(), expects: InterruptedSpeech.queued?(2, 3, 4))
    law(later(), expects: not InterruptedSpeech.queued?(2, 5, 4))
  end
end
