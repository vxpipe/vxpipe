defmodule Vxpipe.CallEngine.AgentTranscriptGapLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.Archive.Policy

  @moduletag :laws

  # Even a permissive retention policy cannot turn a gap into spoken words.
  laws "an archive gap admits only a known reason" do
    law(timeout(), expects: Policy.gap_reason("timeout") == "timeout")
    law(revocation(), expects: Policy.gap_reason("revoked") == "revoked")
    law(text(), expects: Policy.gap_reason("private utterance") == "unavailable")
    law(no_reason(), expects: Policy.gap_reason(nil) == "unavailable")
  end
end
