defmodule Vxpipe.CallEngine.GoogleDuplexTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.Providers.Google.{Duplex, DuplexMedia, LiveInteractions}
  @moduletag :laws

  # The model can still stay silent. This checks which calls ask it to open.
  laws "only a configured greeting invites Duplex to speak first" do
    law(wait_for_caller(), expects: not LiveInteractions.speak_first?(nil))
    law(generated(), expects: LiveInteractions.speak_first?(:generated))
    law(fixed(), expects: LiveInteractions.speak_first?({:fixed, "Welcome."}))
  end

  # One channel of signed 16-bit PCM at 16 kHz, with no scheduler delay.
  laws "the next tick consumes the duration of the last microphone or silence payload" do
    law(microphone(), expects: DuplexMedia.input_ms(640) == 20)
    law(keepalive(), expects: DuplexMedia.input_ms(3_200) == 100)
  end

  # Socket identity and matching the existing interaction are session responsibilities.
  laws "only a requested clean drain authorizes another socket" do
    law(requested(), expects: Duplex.reattach?(true, true))
    law(ambiguous(), expects: not Duplex.reattach?(true, false))
    law(unrequested(), expects: not Duplex.reattach?(false, true))
  end
end
