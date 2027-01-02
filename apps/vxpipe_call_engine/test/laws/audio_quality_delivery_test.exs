defmodule Vxpipe.CallEngine.AudioQualityDeliveryLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case
  alias Vxpipe.CallEngine.Archive.Subscriber
  alias Vxpipe.CallEngine.AudioQuality
  @moduletag :laws

  # Each completion, crash or timeout consumes one attempt. OTP ordering,
  # deadlines and queue admission are covered by the subscriber tests.
  laws "a failing observation can retry once without changing ordinary history" do
    law(first(), expects: Subscriber.retry?(1, 2))
    law(exhausted(), expects: not Subscriber.retry?(2, 2))
    law(ordinary(), expects: Subscriber.retry?(2, :infinity))
  end

  # The tenant-scoped call row and unique index supply the outer identity.
  # JSON encoding and SQL conflict handling are exercised in AudioQualityStoreTest.
  laws "the stream key distinguishes observations within a call" do
    law(remote(),
      expects:
        AudioQuality.stream_key(%{
          participant_id: "p",
          leg_id: "l",
          stream_epoch: "e",
          direction: "outbound",
          observation: "remote"
        }) ===
          ["p", "l", "e", "outbound", "remote"]
    )

    law(playout(),
      expects:
        AudioQuality.stream_key(%{
          participant_id: "p",
          leg_id: "l",
          stream_epoch: "e",
          direction: "outbound",
          observation: "local"
        }) ===
          ["p", "l", "e", "outbound", "local"]
    )
  end
end
