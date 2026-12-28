defmodule Vxpipe.CallEngine.ResponseModelTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.Flow.CapabilityRequirements
  @moduletag :laws

  laws "the response path determines the active capabilities" do
    law(text(), expects: CapabilityRequirements.response_kinds(:llm) == [:llm, :text_to_speech])

    law(native(),
      expects: CapabilityRequirements.response_kinds(:speech_to_speech) == [:speech_to_speech]
    )
  end
end
