defmodule Vxpipe.CallEngine.PlaybackCutoffTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.Speech.Duplex.OutputSegmenter
  alias Vxpipe.CallEngine.Speech.{PlaybackText, TimingSpans}
  alias Vxpipe.Providers.Deepgram.TTSSession
  @moduletag :laws

  # Request-relative nonnegative onsets in milliseconds. -1 represents no
  # confirmed position in this arithmetic model. Fixtures exercise sink errors.
  laws "only words already started may be included" do
    law(exact(), expects: not PlaybackText.started?(100, 100))
    law(inside(), expects: PlaybackText.started?(100, 101))
    law(unknown(), expects: not PlaybackText.started?(0, -1))
  end

  laws "only the request-relative clock preserves fractional milliseconds" do
    law(fractional(), expects: TimingSpans.word_time(42.75, :request_relative) === 42.75)
    law(integral(), expects: TimingSpans.word_time(128, :request_relative) === 128)
    law(malformed(), expects: TimingSpans.word_time("42", :request_relative) === nil)
    law(flush(), expects: TimingSpans.word_time(1520, 1500) === 20)
    law(fractional_flush(), expects: TimingSpans.word_time(1520.75, 1500) === nil)
  end

  # Scale both clocks to microseconds for this integer model of 42.75 ms.
  # Runtime tests cover mixed JSON integers and floats, plus token matching.
  laws "a sub-millisecond onset must precede the credited boundary" do
    law(before(), expects: not PlaybackText.started?(42_750, 42_000))
    law(started(), expects: PlaybackText.started?(42_750, 43_000))
    law(equal(), expects: not PlaybackText.started?(43_000, 43_000))
  end

  # Session labels are approximate. These integer fixtures check the clock
  # conversion and half-open interval after selecting the PCM onset.
  laws "a caption starts after the retained lead and keeps its duration" do
    law(no_lead(), expects: OutputSegmenter.playback_ms(500, 500, 0) == 0)
    law(actual_lead(), expects: OutputSegmenter.playback_ms(500, 500, 20) == 20)
    law(later_word(), expects: OutputSegmenter.playback_ms(620, 500, 300) == 420)

    law(silent(),
      expects: not PlaybackText.started?(OutputSegmenter.playback_ms(500, 500, 300), 300)
    )
  end

  laws "an older speech interval excludes pre-roll and its closing gap" do
    law(earlier(), expects: not OutputSegmenter.covers?(480, 500, 300, 500))
    law(first(), expects: OutputSegmenter.covers?(500, 500, 300, 500))
    law(delayed(), expects: OutputSegmenter.covers?(600, 500, 300, 500))
    law(gap(), expects: not OutputSegmenter.covers?(700, 500, 300, 500))
  end

  laws "a split belongs to one exact, still aligned playback clock" do
    law(matched(), expects: TTSSession.receipt_clock?(true, 200, 200))
    law(stale(), expects: not TTSSession.receipt_clock?(true, 200, 100))
    law(lost(), expects: not TTSSession.receipt_clock?(false, 200, 200))
  end
end
