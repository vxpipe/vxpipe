defmodule Vxpipe.CallEngine.ContextTTSCreditTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.Speech.ContextTTSSession
  @moduletag :laws

  # Negotiated mono linear16 formats. Real channel tests verify the byte stream,
  # final short chunk and provider acknowledgement after the last credit.
  laws "one credit targets half a second within whole-sample and byte bounds" do
    law(room(), expects: ContextTTSSession.credit_bytes(16_000) == 16_000)
    law(provider(), expects: ContextTTSSession.credit_bytes(24_000) == 24_000)
    law(odd_rate(), expects: ContextTTSSession.credit_bytes(11_025) == 11_024)
    law(minimum(), expects: ContextTTSSession.credit_bytes(1) == 2)
    law(high_rate(), expects: ContextTTSSession.credit_bytes(96_000) == 65_536)
  end

  # The socket associates untagged audio with the current utterance until final.
  laws "only the active, uncancelled context can submit audio" do
    law(active(), expects: ContextTTSSession.accept_audio?(true, false, true))
    law(draining(), expects: not ContextTTSSession.accept_audio?(true, true, true))
    law(idle(), expects: not ContextTTSSession.accept_audio?(false, false, true))
    law(stale(), expects: not ContextTTSSession.accept_audio?(true, false, false))
  end
end
