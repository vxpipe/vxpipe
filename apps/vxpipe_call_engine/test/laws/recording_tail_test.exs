defmodule Vxpipe.CallEngine.RecordingTailLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  @moduletag :laws

  alias Vxpipe.CallEngine.RoomMixer.{
    OpeningGate,
    RecordingPositions,
    RecordingSelection,
    RecordingTail
  }

  # Admission uses the unrounded start. At 16 kHz a room that opens at
  # 119 ms accepts sample 1,904 and can save the entire frame at 139 ms.
  def allowed?(origin, start) do
    gate = %OpeningGate{
      minimum_timestamp: 1_904,
      clock: nil,
      clock_origin_ms: 0,
      sample_rate: 16_000
    }

    OpeningGate.admits_recording?(gate, %{origin: origin, timestamp: start})
  end

  laws "the opening only gates participant audio and clipping uses the exact start" do
    law(early(), expects: allowed?(:participant, 1_903) == false)
    law(cue(), expects: allowed?(:room, 1_903) == true)
    law(first(), expects: allowed?(:participant, 1_904) == true)
    law(confirmed(), expects: RecordingTail.retained_samples(1_904, 2_224, 320) == 320)
    law(after_cutoff(), expects: RecordingTail.retained_samples(1_920, 1_904, 320) == 0)
    law(queued(), expects: RecordingTail.retained_samples(1_920, 2_000, 320, {2_096, 2_240}) == 0)

    law(caught_up(),
      expects: RecordingTail.retained_samples(1_920, 2_240, 320, {2_096, 2_240}) == 320
    )

    law(one_ms(), expects: RecordingTail.retained_samples(1_920, 1_936, 320) == 16)
  end

  # Compare listener starts in samples. Bucket membership alone cannot
  # identify copies. Runtime checks exercise both arrival orders and ranks.
  laws "near listener copies can straddle a boundary but adjacent frames stay distinct" do
    law(across(), expects: RecordingSelection.overlap?(1_904, 1_920, 320) == true)
    law(reverse(), expects: RecordingSelection.overlap?(1_920, 1_904, 320) == true)
    law(skew(), expects: RecordingSelection.overlap?(1_920, 2_239, 320) == true)
    law(next(), expects: RecordingSelection.overlap?(1_920, 2_240, 320) == false)
  end

  # Mixer admission supplies complete PCM frames on the room sample clock.
  # Runtime tests cover the recording policy, queue ownership and handoff.
  laws "record only the elapsed samples of an admitted final frame" do
    law(before_room(), expects: RecordingTail.elapsed_samples(998, 1_000, 16_000) == 0)
    law(cutoff(), expects: RecordingTail.elapsed_samples(66_110, 1_000, 16_000) == 1_041_760)
    law(full(), expects: RecordingTail.retained_samples(0, 320, 320) == 320)
    law(partial(), expects: RecordingTail.retained_samples(1_041_600, 1_041_760, 320) == 160)
    law(boundary(), expects: RecordingTail.retained_samples(320, 320, 320) == 0)
    law(future(), expects: RecordingTail.retained_samples(640, 320, 320) == 0)
    law(wideband(), expects: RecordingTail.retained_samples(960, 1_440, 960) == 480)
  end

  # The source supplies a new reference per run. Runtime tests verify
  # matching PCM, credential checks and non-contiguous written ranges.
  laws "an inferred run requires consecutive deliveries without a pause" do
    law(drift(), expects: RecordingPositions.continuous?(21, 20, 336, 0, 320))
    law(skipped(), expects: not RecordingPositions.continuous?(22, 20, 336, 0, 320))
    law(paused(), expects: not RecordingPositions.continuous?(21, 20, 640, 0, 320))
    law(rewound(), expects: not RecordingPositions.continuous?(21, 20, 100, 120, 320))
  end

  laws "a listener can only repeat positions actually written in a contiguous run" do
    law(before(), expects: not RecordingPositions.contains?(20, 41, 19))
    law(first_written(), expects: RecordingPositions.contains?(20, 41, 20))
    law(last(), expects: RecordingPositions.contains?(20, 41, 41))
    law(not_written(), expects: not RecordingPositions.contains?(20, 41, 42))
  end

  # Both offers here name distinct positions on one authorized source.
  # Only an earlier flush can turn a missing packet into late backfill.
  laws "a delayed position yields to the current stream after the writer passes it" do
    law(ordered(), expects: RecordingSelection.prefer_position?(1, false, 6, false))
    law(ahead(), expects: not RecordingSelection.prefer_position?(6, false, 1, false))
    law(late(), expects: not RecordingSelection.prefer_position?(1, true, 4, false))
    law(current(), expects: RecordingSelection.prefer_position?(4, false, 1, true))
  end
end
