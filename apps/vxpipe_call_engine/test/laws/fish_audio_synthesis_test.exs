defmodule Vxpipe.Providers.FishAudio.SynthesisTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.Providers.FishAudio.TTSSocket
  @moduletag :laws

  # Wire tests cover MessagePack decoding, held audio and the one-second fallback.
  laws "only a successful finish after stop can release the connection" do
    law(done(), expects: TTSSocket.completed?(true, true))
    law(early(), expects: not TTSSocket.completed?(false, true))
    law(rejected(), expects: not TTSSocket.completed?(true, false))
    law(invalid(), expects: not TTSSocket.completed?(false, false))
  end
end
