defmodule Vxpipe.CallEngine.Speech.ClipGrantLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.Speech.ClipGrant

  @moduletag :laws
  @origin %{audio_interval: 2, listener_interval: 3, transcript_interval: 4}

  # The output owner records the final count. Only the serialized STT
  # input owner advances the accepted count. A zero seal means still open.
  laws "only the exact sealed, positive prefix can be published" do
    law(exact(), expects: ClipGrant.sealed_samples?(640, 640))
    law(empty(), expects: not ClipGrant.sealed_samples?(0, 0))
    law(unsealed(), expects: not ClipGrant.sealed_samples?(0, 320))
    law(short(), expects: not ClipGrant.sealed_samples?(640, 320))
    law(overrun(), expects: not ClipGrant.sealed_samples?(320, 640))
  end

  # The policy authority gives each changed route a new interval. Restoring
  # access after a hold never restores the earlier permission to send PCM.
  laws "only the same audio, listener and transcript intervals admit a clip" do
    law(valid(), expects: ClipGrant.same_intervals?(@origin, 2, 3, 4))
    law(held(), expects: not ClipGrant.same_intervals?(@origin, 5, 3, 4))
    law(listener(), expects: not ClipGrant.same_intervals?(@origin, 2, 5, 4))
    law(text(), expects: not ClipGrant.same_intervals?(@origin, 2, 3, 5))
    law(swapped(), expects: not ClipGrant.same_intervals?(@origin, 3, 2, 4))
  end
end
