defmodule Vxpipe.CallEngine.GoogleLiveTranscriptsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Providers.Google.LiveTranscripts
  @moduletag :laws

  # Wire IDs and sources are decoded by the adapter. These facts cover admission only.
  laws "a transcript cannot change its source or reopen after stop" do
    law(valid(), expects: LiveTranscripts.accept?(false, true))
    law(crossed(), expects: not LiveTranscripts.accept?(false, false))
    law(retired(), expects: not LiveTranscripts.accept?(true, true))
  end
end
