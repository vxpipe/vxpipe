defmodule Vxpipe.Providers.OpenAI.GPTLiveOpeningLawTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Providers.OpenAI.GPTLiveOpening
  @moduletag :laws

  # Wire decoding identifies a single leading ASCII space on a fixed greeting.
  # The remaining transcript and audio bounds still require exact verification.
  laws "only the first fragment can lose an unrequested separator" do
    law(initial(), expects: GPTLiveOpening.drop_separator?(0, false))
    law(authored(), expects: not GPTLiveOpening.drop_separator?(0, true))
    law(internal(), expects: not GPTLiveOpening.drop_separator?(1, false))
  end
end
