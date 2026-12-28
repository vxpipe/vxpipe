defmodule Vxpipe.CallEngine.Speech.ResponsePathTest do
  use ExUnit.Case, async: true
  alias Vxpipe.CallEngine.{Flow.CapabilityRequirements, ModelCatalog}
  alias Vxpipe.CallEngine.Speech.ResponsePath

  test "installed models advertise the same reply source used for planning" do
    assert {:ok, providers} = ModelCatalog.providers("speech_to_speech")

    for provider <- providers do
      assert {:ok, models} = ModelCatalog.models(provider.id, "speech_to_speech")

      for model <- models do
        assert is_boolean(model.requires_llm)
        selection = %{provider: provider.id, model: model.id}
        path = ResponsePath.resolve(:speech_to_speech, selection)
        assert model.requires_llm == (path == :speech_with_llm)

        assert ResponsePath.resolve(:speech_to_speech, %{
                 "provider" => provider.id,
                 "model" => model.id
               }) == path
      end
    end
  end

  test "an editable option cannot grant an independent language model or switch the response owner" do
    selection = %{"provider" => "openai", "model" => "gpt-live-1.2", "requires_llm" => true}
    defaults = %{"speech_to_speech" => selection, "llm" => %{"provider" => "fixture"}}

    assert [%{kind: :speech_to_speech}] =
             CapabilityRequirements.response_uses("agent", :speech_to_speech, %{}, defaults)

    assert ResponsePath.resolve(:llm, selection) == :llm_tts
  end

  test "a second provider can opt in through its descriptor alone" do
    assert ResponsePath.from_descriptor(%{id: "other", requires_llm: true}) == :speech_with_llm
    assert ResponsePath.kinds(:speech_with_llm) == [:speech_to_speech, :llm]
    assert ResponsePath.from_descriptor(%{id: "other", requires_llm: false}) == :native_speech
    assert ResponsePath.from_descriptor(%{id: "other"}) == :native_speech
  end
end
