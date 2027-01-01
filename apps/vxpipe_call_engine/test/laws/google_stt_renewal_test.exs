defmodule Vxpipe.Providers.Google.STTRenewalTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Providers.Google.STTSession
  @moduletag :laws

  # Inputs are non-negative accumulated linear16 bytes and queued operations.
  # The session tests cover monitor ordering, setup acknowledgement and FIFO.
  laws "renewal bounds both the audio backlog and the number of operations" do
    law(full(), expects: STTSession.fits?(64_000, 200))
    law(overflow(), expects: not STTSession.fits?(64_002, 2))
    law(tiny_frames(), expects: not STTSession.fits?(402, 201))
  end
end
