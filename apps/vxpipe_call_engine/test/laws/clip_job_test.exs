defmodule Vxpipe.CallEngine.Speech.ClipJobLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.Speech.{ClipJob, ClipTranscript}
  @moduletag :laws

  # The descriptor supplies a positive sample rate for mono signed little-endian PCM.
  laws "a clip needs whole samples, bounded duration, bounded bytes and live authority" do
    law(full(), expects: ClipJob.allowed?(2_880_000, 48_000, 5_000))
    law(empty(), expects: not ClipJob.allowed?(0, 16_000, 1))
    law(unaligned(), expects: not ClipJob.allowed?(3, 16_000, 1))
    law(over_duration(), expects: not ClipJob.allowed?(960_002, 16_000, 1))
    law(over_bytes(), expects: not ClipJob.allowed?(2_880_002, 96_000, 1))
    law(expired(), expects: not ClipJob.allowed?(2, 16_000, 0))
    law(late(), expects: not ClipJob.allowed?(2, 16_000, -1))
    law(over_budget(), expects: not ClipJob.allowed?(2, 16_000, 5_001))
  end

  # A retry uses the original absolute expiry, even if an earlier job is retiring.
  laws "a reservation can wait only inside the original five seconds" do
    law(last_ms(), expects: ClipJob.within_budget?(1))
    law(whole_budget(), expects: ClipJob.within_budget?(5_000))
    law(elapsed(), expects: not ClipJob.within_budget?(0))
    law(expanded(), expects: not ClipJob.within_budget?(5_001))
  end

  # The byte count includes the next segment and any separator.
  laws "an additional distinct final fits both memory limits" do
    law(last_final(), expects: ClipTranscript.fits?(63, 65_536))
    law(over_count(), expects: not ClipTranscript.fits?(64, 65_536))
    law(over_text(), expects: not ClipTranscript.fits?(0, 65_537))
  end
end
