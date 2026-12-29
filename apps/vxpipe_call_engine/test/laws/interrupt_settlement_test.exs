defmodule Vxpipe.CallEngine.InterruptSettlementTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  @moduletag :laws
  alias Vxpipe.CallEngine.AgentRuntime.Coordinator.History

  # Tokens stand for connection, correlation and command IDs in one activation.
  # The room supplies the keys of turns it will settle on a successful interrupt.
  laws "only the exact room-owned interruption can skip untracked settlement" do
    law(exact(),
      expects: History.room_settles?(:host_settled, {1, 2, 3}, [{1, 2, 4}, {1, 2, 3}])
    )

    law(unlisted(), expects: not History.room_settles?(:host_settled, {1, 2, 3}, []))

    law(generated(),
      expects: not History.room_settles?(:generated, {1, 2, 3}, [{1, 2, 3}])
    )

    law(different_turn(),
      expects:
        not History.room_settles?(:host_settled, {1, 2, 3}, [{4, 2, 3}, {1, 4, 3}, {1, 2, 4}])
    )
  end
end
