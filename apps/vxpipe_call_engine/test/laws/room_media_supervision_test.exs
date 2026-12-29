defmodule Vxpipe.CallEngine.RoomMediaSupervisionTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  @moduletag :laws
  alias Vxpipe.CallEngine.RoomIncarnationSupervisor

  # Tokens stand for child specs. The room owner registers both media workers
  # with policy at startup. OTP stops children in reverse declaration order.
  laws "the room owner stops before policy and policy stops before its room-wide enforcers" do
    law(planned_room(),
      expects:
        RoomIncarnationSupervisor.media_children(%{
          router: [:router],
          mixer: [:mixer],
          policy: [:policy],
          owner: :owner
        }) == [:router, :mixer, :policy, :owner]
    )

    law(unplanned_room(),
      expects:
        RoomIncarnationSupervisor.media_children(%{
          router: [],
          mixer: [],
          policy: [],
          owner: :owner
        }) == [:owner]
    )
  end
end
