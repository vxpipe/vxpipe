defmodule Vxpipe.Gateway.WebRTC.PCMReuseLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Gateway.WebRTC.PCMReuse

  @moduletag :laws

  # Pipeline identity and policy validation precede this check. A new
  # permission interval owns a fresh pipeline. Native position and payload
  # checks after jitter are exercised against independent decoders in ExUnit.
  laws "only a continuous speech history can enter a room pipeline" do
    law(common_start(), expects: PCMReuse.matches?(:fresh, :decoder, :epoch, 1))
    law(late_start(), expects: not PCMReuse.matches?(:fresh, :decoder, :epoch, 2))
    law(next(), expects: PCMReuse.matches?({:decoder, :epoch, 2}, :decoder, :epoch, 2))
    law(stale_source(), expects: not PCMReuse.matches?({:decoder, :new, 2}, :decoder, :old, 2))
    law(reset(), expects: not PCMReuse.matches?({:a, :epoch, 2}, :b, :epoch, 2))
    law(skipped(), expects: not PCMReuse.matches?({:a, :epoch, 2}, :a, :epoch, 3))
    law(duplicate(), expects: not PCMReuse.matches?({:a, :epoch, 2}, :a, :epoch, 1))
    law(retired(window, epoch, n), expects: not PCMReuse.matches?(:independent, window, epoch, n))
  end
end
