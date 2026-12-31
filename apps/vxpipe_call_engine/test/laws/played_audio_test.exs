defmodule Vxpipe.CallEngine.Speech.PlayedAudioLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.Media.PlayoutClock
  alias Vxpipe.CallEngine.Speech.PlayedAudio
  @moduletag :laws

  # One writer at the native sink, one credit per nonempty frame.
  laws "a receipt advances only for a contiguous stream from the first accepted frame" do
    law(first(), expects: PlayoutClock.consecutive?(0, 1, true))
    law(same_owner(), expects: PlayoutClock.same_stream?(%{accepted: 1}, %{accepted: 1}))
    law(different_owner(), expects: not PlayoutClock.same_stream?(%{accepted: 1}, %{accepted: 2}))
    law(untracked(), expects: not PlayoutClock.same_stream?(%{accepted: 1}, nil))
    law(continuous(), expects: PlayoutClock.consecutive?(1, 2, false))
    law(restarted(), expects: not PlayoutClock.consecutive?(1, 2, true))
    law(missing(), expects: not PlayoutClock.consecutive?(1, 3, false))
    law(duplicate(), expects: not PlayoutClock.consecutive?(1, 1, false))
    law(missing_head(), expects: not PlayoutClock.consecutive?(0, 1, false))
    law(discarded(), expects: not PlayoutClock.consecutive?(-1, 1, true))
  end

  # Inputs are whole signed 16-bit mono samples and local elapsed
  # milliseconds for one recipient. Runtime tests bind the exact token.
  laws "played samples exclude unheard and padded bytes" do
    law(interrupted(), expects: PlayedAudio.prefix_bytes(320_000, 16_000, 2_000) == 64_000)
    law(packet(), expects: PlayedAudio.prefix_bytes(962, 16_000, 40) == 962)
    law(early(), expects: PlayedAudio.prefix_bytes(962, 16_000, 20) == 640)
    law(silent(), expects: PlayedAudio.prefix_bytes(962, 16_000, 0) == 0)
    law(fraction(), expects: PlayedAudio.prefix_bytes(962, 44_100, 1) == 88)
  end

  laws "neither the lower rate nor the higher rate evades retention bounds" do
    law(duration_limit(), expects: PlayedAudio.fits?(960_000, 16_000))
    law(too_long(), expects: not PlayedAudio.fits?(960_002, 16_000))
    law(byte_limit(), expects: PlayedAudio.fits?(1_048_576, 48_000))
    law(too_large(), expects: not PlayedAudio.fits?(1_048_578, 48_000))
  end
end
