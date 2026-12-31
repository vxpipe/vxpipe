defmodule Vxpipe.CallEngine.Speech.PlaybackReceiptLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.Speech.Playback
  @moduletag :laws

  # The capability first checks sink and output identity. Only completed
  # durations and successful, typed interrupt replies supply a measurement.
  laws "local silence requires an actual zero-duration receipt" do
    law(zero(), expects: Playback.receipt(0) == {:ok, 0})
    law(frame(), expects: Playback.receipt(20) == {:ok, 20})
    law(missing(), expects: Playback.receipt(nil) == :unknown)
    law(invalid(), expects: Playback.receipt(-1) == :unknown)
  end
end
