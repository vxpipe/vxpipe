defmodule Vxpipe.CallEngine.Capability.SpeechToSpeechCutoffTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Capability.SpeechToSpeech.OutputTranscript

  test "GPT-Live rounds through deltas but never guesses later words within an approximate fragment" do
    output = %{
      fragments: [{180, 300, "wn fox"}, {100, 180, " bro"}, {0, 100, "Quick"}],
      pending_text: nil
    }

    assert OutputTranscript.prefix(output, 101, :openai) == "Quick brown"
    assert OutputTranscript.prefix(output, 100, :openai) == "Quick"
    assert OutputTranscript.prefix(output, 120, :openai) == "Quick brown"
    assert OutputTranscript.prefix(output, 185, :openai) == "Quick brown"
    assert OutputTranscript.prefix(output, 300, :openai) == "Quick brown fox"
    assert OutputTranscript.prefix(output, 0, :openai) == nil
    assert OutputTranscript.prefix(output, :unknown, :openai) == nil
  end

  test "Gemini only uses supplied word offsets, never burst associations or untimed finals" do
    output = %{
      pending_text: "Quick brown fox",
      fragments: [],
      word_spans: [{"Quick", 0, 100}, {" brown", 120, 180}, {" fox", 180, 380}]
    }

    assert OutputTranscript.prefix(output, 150, :google) == "Quick brown"
    assert OutputTranscript.prefix(%{output | word_spans: nil}, 150, :google) == nil

    assert OutputTranscript.prefix(
             %{output | word_spans: nil, fragments: [{0, 100, "Quick"}]},
             150,
             :google
           ) == nil

    assert OutputTranscript.prefix(%{output | word_spans: nil}, 150, :elevenlabs) == nil
  end

  test "a provider receipt extending beyond playback must never be expanded" do
    output = %{fragments: [{0, 250, "One and two."}], pending_text: nil}
    assert OutputTranscript.prefix(output, 200, :fish_audio) == nil
    assert OutputTranscript.prefix(output, 250, :fish_audio) == "One and two."
  end
end
