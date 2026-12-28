defmodule Vxpipe.CallEngine.FishLiveTurnsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Providers.FishAudio.{LiveOutput, LiveTurns}
  @moduletag :laws

  # The room additionally bounds accepted text by its measured playout duration.
  laws "only an intact completed reply can dispense with word alignment" do
    law(whole(), expects: LiveOutput.confirmed?(false, true, true, false))
    law(partial(), expects: not LiveOutput.confirmed?(false, true, false, false))
    law(interrupted(), expects: not LiveOutput.confirmed?(false, false, true, false))
    law(cancelled(), expects: not LiveOutput.confirmed?(false, true, true, true))
    law(aligned_prefix(), expects: LiveOutput.confirmed?(true, false, false, true))
  end

  laws "only alignment can confirm a prefix shorter than the full PCM" do
    law(queued(), expects: LiveOutput.playback_boundary(false, 20, 1920) == 40)
    law(aligned(), expects: LiveOutput.playback_boundary(true, 20, 1920) == 20)
    law(fraction(), expects: LiveOutput.playback_boundary(false, 20, 962) == 21)
    law(longer(), expects: LiveOutput.playback_boundary(false, 30, 960) == 30)
  end

  # Wire decoding, unique turn IDs and hold ordering are tested at the session boundary.
  laws "only a committed caller turn outside a hold can reach the language model" do
    law(committed(), expects: LiveTurns.admissible?(false, true, true))
    law(held(), expects: not LiveTurns.admissible?(true, true, true))
    law(eager(), expects: not LiveTurns.admissible?(false, false, true))
    law(backchannel(), expects: not LiveTurns.admissible?(false, true, false))
  end
end
