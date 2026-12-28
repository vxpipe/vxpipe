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
end
