defmodule Vxpipe.CallEngine.Speech.STTSegmentsLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.CallEngine.Speech.STTSegments
  @moduletag :laws

  # Keys are monotonic within one allocation. The open reference is represented
  # by a token. The live wrapper tests cover retirement and allocation replacement.
  laws "a repeated final cannot revise the next segment" do
    law(replayed(), expects: STTSegments.retired?(1, 1))
    law(older(), expects: STTSegments.retired?(1, 2))
    law(fresh(), expects: not STTSegments.retired?(2, 1))
  end

  laws "only a matching pause closes an open provider-owned turn" do
    law(matched(), expects: STTSegments.end_turn?(false, :open, nil, 2, 2))
    law(repeat_pause(), expects: not STTSegments.end_turn?(false, nil, nil, 2, 2))
    law(stale_pause(), expects: not STTSegments.end_turn?(false, :open, nil, 2, 1))
    law(incomplete(), expects: not STTSegments.end_turn?(false, :open, 3, 2, 2))
    law(local(), expects: not STTSegments.end_turn?(true, :open, nil, 2, 2))
  end
end
