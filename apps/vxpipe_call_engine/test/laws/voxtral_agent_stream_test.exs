defmodule Vxpipe.Providers.Mistral.AgentStreamLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Providers.Mistral.AgentStream
  alias Vxpipe.CallEngine.Speech.ClipPermit
  @moduletag :laws

  # The adapter verifies the wire and the job owner. The service supplies
  # ordered, uncorrelated flush acknowledgements on the one connection.
  laws "only a sent range can await an acknowledgement, which excludes newer audio" do
    law(first_packet(), expects: AgentStream.accepts?(:ready, :send_audio))
    law(another_packet(), expects: AgentStream.accepts?(:sending, :send_audio))
    law(early(), expects: not AgentStream.accepts?(:opening, :send_audio))
    law(empty(), expects: not AgentStream.accepts?(:ready, :flush))
    law(seal(), expects: AgentStream.accepts?(:sending, :flush))
    law(overlap(), expects: not AgentStream.accepts?(:flushing, :send_audio))
    law(second_flush(), expects: not AgentStream.accepts?(:flushing, :flush))
    law(interim(), expects: AgentStream.accepts?(:sending, :delta))
    law(last_word(), expects: AgentStream.accepts?(:flushing, :delta))
    law(stale_word(), expects: not AgentStream.accepts?(:ready, :delta))
    law(complete(), expects: AgentStream.accepts?(:flushing, :flushed))
    law(premature(), expects: not AgentStream.accepts?(:sending, :flushed))
    law(duplicate(), expects: not AgentStream.accepts?(:ready, :flushed))
  end

  # Atomic reads supply the original permit and the latest sealed deadline.
  laws "a queued command loses permission on revocation or expiry" do
    law(valid(), expects: ClipPermit.dispatchable?(0, 20, 19))
    law(held(), expects: not ClipPermit.dispatchable?(1, 20, 19))
    law(expired(), expects: not ClipPermit.dispatchable?(0, 20, 20))
  end
end
