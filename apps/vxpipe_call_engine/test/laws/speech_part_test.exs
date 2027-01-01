defmodule Vxpipe.CallEngine.SpeechPartTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.Capability.TextToSpeech.Parts
  @moduletag :laws

  # Size in UTF-8 bytes after choosing a whole grapheme boundary. The adapter
  # decision includes its own text and character limits, tested with real models.
  laws "each submitted part must pass both limits" do
    law(exact(), expects: Parts.allowed?(4096, true))
    law(overflow(), expects: not Parts.allowed?(4097, true))
    law(model_limit(), expects: not Parts.allowed?(1001, false))
    law(empty(), expects: not Parts.allowed?(0, true))
  end
end
