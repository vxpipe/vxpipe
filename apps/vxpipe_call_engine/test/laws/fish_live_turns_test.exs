defmodule Vxpipe.CallEngine.FishLiveTurnsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Providers.FishAudio.LiveTurns
  @moduletag :laws

  # Wire decoding, unique turn IDs and hold ordering are tested at the session boundary.
  laws "only a committed caller turn outside a hold can reach the language model" do
    law(committed(), expects: LiveTurns.admissible?(false, true, true))
    law(held(), expects: not LiveTurns.admissible?(true, true, true))
    law(eager(), expects: not LiveTurns.admissible?(false, false, true))
    law(backchannel(), expects: not LiveTurns.admissible?(false, true, false))
  end
end
