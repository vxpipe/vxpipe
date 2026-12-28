defmodule Vxpipe.CallEngine.SpeechSelectionTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Providers.OpenAI.GPTLive

  @moduletag :laws

  laws "a speech revision chooses its own delegated default" do
    law(original(), expects: GPTLive.default_backend("gpt-live-1") == "gpt-5")
    law(first_revision(), expects: GPTLive.default_backend("gpt-live-1.1") == "gpt-6-luna")
    law(current(), expects: GPTLive.default_backend("gpt-live-1.2") == "gpt-6-luna")
  end

  alias Vxpipe.Providers.Google.STS

  laws "only the new turn-based Gemini models use the extended voice API" do
    law(original_catalog(), expects: not STS.extended_voices?("gemini-3.8-live"))
    law(four(), expects: STS.extended_voices?("gemini-4-live"))
    law(one(), expects: STS.extended_voices?("gemini-live-1"))
    law(separate_protocol(), expects: not STS.extended_voices?("gemini-live-duplex-1"))
  end
end
