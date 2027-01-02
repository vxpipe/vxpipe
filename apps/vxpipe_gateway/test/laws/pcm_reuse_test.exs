defmodule Vxpipe.Gateway.WebRTC.PCMReuseLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Gateway.WebRTC.PCMReuse

  @moduletag :laws

  # A fresh pipeline belongs to one validated room, connection, track and
  # permission interval. The native decoder repeats the position check after
  # jitter. Runtime tests cover that ordering and byte-for-byte codec state.
  laws "a speech occurrence is bound to the current source and predecessor" do
    law(common_reset(), expects: PCMReuse.matches?(:fresh, :decoder, :epoch, 1))
    law(late_listener(), expects: not PCMReuse.matches?(:fresh, :decoder, :epoch, 2))

    law(next_packet(),
      expects: PCMReuse.matches?({:decoder, :epoch, 2}, :decoder, :epoch, 2)
    )

    law(stale_epoch(),
      expects: not PCMReuse.matches?({:decoder, :new, 2}, :decoder, :old, 2)
    )

    law(replaced_decoder(),
      expects: not PCMReuse.matches?({:new, :epoch, 2}, :old, :epoch, 2)
    )

    law(missing_predecessor(),
      expects: not PCMReuse.matches?({:decoder, :epoch, 2}, :decoder, :epoch, 3)
    )

    law(replay(),
      expects: not PCMReuse.matches?({:decoder, :epoch, 2}, :decoder, :epoch, 1)
    )

    law(retired(window, epoch, position),
      expects: not PCMReuse.matches?(:independent, window, epoch, position)
    )
  end
end
