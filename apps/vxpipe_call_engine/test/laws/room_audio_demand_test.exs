defmodule Vxpipe.CallEngine.RoomAudioDemandLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.MediaPolicy.RoomAudioDemand

  @moduletag :laws

  # Inputs describe one present media source. Runtime tests cover membership,
  # the route graph and the resolution of individual recording targets.
  laws "only a listener or a permitted selected track needs room input" do
    law(route(permitted, selected), expects: RoomAudioDemand.required?(true, permitted, selected))
    law(selected(), expects: RoomAudioDemand.required?(false, true, true))
    law(permission_only(), expects: not RoomAudioDemand.required?(false, true, false))
    law(denial(selected), expects: not RoomAudioDemand.required?(false, false, selected))
  end
end
