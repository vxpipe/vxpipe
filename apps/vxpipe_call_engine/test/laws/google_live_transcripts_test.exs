defmodule Vxpipe.CallEngine.GoogleLiveTranscriptsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Providers.Google.LiveTranscripts
  @moduletag :laws

  # Only final deltas are buffered. The output segmenter owns the playback boundary.
  laws "only buffered model text can join the active audio burst" do
    law(voice(), expects: LiveTranscripts.attach?("model", true, true))
    law(caller(), expects: not LiveTranscripts.attach?("user", true, true))
    law(silent(), expects: not LiveTranscripts.attach?("model", false, true))
    law(discarded(), expects: not LiveTranscripts.attach?("model", true, false))
  end

  # Wire IDs and sources are decoded by the adapter. These facts cover admission only.
  laws "a transcript cannot change its source or reopen after stop" do
    law(valid(), expects: LiveTranscripts.accept?(false, true))
    law(crossed(), expects: not LiveTranscripts.accept?(false, false))
    law(retired(), expects: not LiveTranscripts.accept?(true, true))
  end
end
