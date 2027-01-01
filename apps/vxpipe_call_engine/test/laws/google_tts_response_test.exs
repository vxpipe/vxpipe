defmodule Vxpipe.Providers.Google.TTSResponseTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Providers.Google.TTSRequest

  @moduletag :laws

  # Req provides the HTTP status with each chunk. Loopback tests verify that
  # the driver checks it before any audio reaches the session.
  laws "Google synthesis admits audio only from a successful stream" do
    law(success(), expects: TTSRequest.streamable?(200))
    law(redirect(), expects: not TTSRequest.streamable?(302))
    law(quota(), expects: not TTSRequest.streamable?(429))
    law(unavailable(), expects: not TTSRequest.streamable?(503))
  end
end
