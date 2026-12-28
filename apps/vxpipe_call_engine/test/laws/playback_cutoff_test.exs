defmodule Vxpipe.CallEngine.PlaybackCutoffTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.Speech.PlaybackText
  alias Vxpipe.Providers.Deepgram.TTSSession
  @moduletag :laws

  # Request-relative nonnegative onsets in milliseconds. -1 represents no
  # confirmed position in this arithmetic model. Fixtures exercise sink errors.
  laws "only words already started may be included" do
    law(exact(), expects: not PlaybackText.started?(100, 100))
    law(inside(), expects: PlaybackText.started?(100, 101))
    law(unknown(), expects: not PlaybackText.started?(0, -1))
  end

  laws "a split belongs to one exact, still aligned playback clock" do
    law(matched(), expects: TTSSession.receipt_clock?(true, 200, 200))
    law(stale(), expects: not TTSSession.receipt_clock?(true, 200, 100))
    law(lost(), expects: not TTSSession.receipt_clock?(false, 200, 200))
  end
end
