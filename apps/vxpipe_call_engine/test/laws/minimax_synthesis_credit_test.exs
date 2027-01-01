defmodule Vxpipe.Providers.MiniMax.SynthesisCreditTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Providers.MiniMax.{TTSSession, TTSSocket}
  @moduletag :laws

  # Mono linear16 carries two bytes per sample. Only the two negotiated
  # output rates are admitted. Transport tests cover splitting and cancellation.
  laws "a MiniMax credit holds at most 100 ms of speech" do
    law(phone(), expects: TTSSession.credit_bytes(16_000) == 3200)
    law(native(), expects: TTSSession.credit_bytes(24_000) == 4800)
  end

  laws "a cancelled request retains the socket until both receipts arrive" do
    law(both(), expects: TTSSocket.settled?(true, true))
    law(only_flush(), expects: not TTSSocket.settled?(true, false))
    law(only_cancel(), expects: not TTSSocket.settled?(false, true))
    law(neither(), expects: not TTSSocket.settled?(false, false))
  end
end
