defmodule Vxpipe.CallEngine.Capability.SpeechToSpeechCutoffTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Capability.SpeechToSpeech.OutputTranscript

  test "GPT-Live rounds through deltas but never guesses later words within an approximate fragment" do
    output = %{
      fragments: [{180, 300, "wn fox"}, {100, 180, " bro"}, {0, 100, "Quick"}],
      pending_text: nil
    }

    assert OutputTranscript.prefix(output, 101, :fragment) == "Quick brown"
    assert OutputTranscript.prefix(output, 100, :fragment) == "Quick"
    assert OutputTranscript.prefix(output, 120, :fragment) == "Quick brown"
    assert OutputTranscript.prefix(output, 185, :fragment) == "Quick brown"
    assert OutputTranscript.prefix(output, 300, :fragment) == "Quick brown fox"
    assert OutputTranscript.prefix(output, 0, :fragment) == nil
    assert OutputTranscript.prefix(output, :unknown, :fragment) == nil
  end

  test "a partly played GPT-Live caption cannot credit an entire unsegmented phrase" do
    for {caption, expected} <- [
          {"Really?—Yes.", "Really?"},
          {"One—two—three", "One"},
          {"Stop!Wait!Listen!", "Stop!"},
          {"أجل؟نعم؟ربما؟", "أجل"},
          {"हां।नहीं।बिलकुल", "हां"},
          {"ממש׃כן׃לא", "ממש"},
          {"你好。再见。", nil},
          {"你好。 再见。", nil},
          {"北京欢迎你 请稍后", nil},
          {"สวัสดีครับ", nil},
          {"3.14 seconds", "3.14"},
          {"$5,000 now", "$5,000"},
          {"10:30 tomorrow", "10:30"},
          {"3/4 cup", "3/4"},
          {"example.com now", "example.com"},
          {"a.m. today", "a.m."},
          {"50% off", "50%"},
          {"“Don't” leave", "“Don't”"},
          {"re-enter now", "re-enter"},
          {" Again again", " Again"}
        ] do
      output = %{fragments: [{0, 1_000, caption}]}
      assert OutputTranscript.prefix(output, 20, :fragment) == expected
      assert OutputTranscript.prefix(output, 1_000, :fragment) == caption
    end
  end

  test "withholding a partial caption keeps the complete deltas before it" do
    output = %{fragments: [{100, 500, " 再见。"}, {0, 100, "你好。"}]}
    assert OutputTranscript.prefix(output, 120, :fragment) == "你好。"
    assert OutputTranscript.prefix(output, 500, :fragment) == "你好。 再见。"
  end

  test "a zero-length caption at the exact interruption has not started" do
    for fragments <- [
          [{300, 300, "Hello world."}],
          [{300, 500, "Bien?"}, {300, 300, "¿"}]
        ] do
      assert OutputTranscript.prefix(%{fragments: fragments}, 300, :fragment) == nil
    end
  end

  test "an estimated overrun only settles with complete GPT-Live playback" do
    descriptor = %{
      output_timing: :fragment,
      format: %{sample_rate: 24_000, channels: 1}
    }

    output = %{fragments: [{300, 560, "Hello there."}], input_samples: 540 * 24}
    assert OutputTranscript.completed_text(output, 540, descriptor) == "Hello there."
    assert OutputTranscript.completed_text(output, 539, descriptor) == nil
    assert OutputTranscript.prefix(output, 539, :fragment) == "Hello"
    assert OutputTranscript.prefix(output, 300, :fragment) == nil

    longer = %{output | fragments: [{300, 841, "Hello there."}]}
    assert OutputTranscript.completed_text(longer, 540, descriptor) == nil

    stereo = %{descriptor | format: %{sample_rate: 24_000, channels: 2}}

    assert OutputTranscript.completed_text(%{output | input_samples: 540 * 48}, 540, stereo) ==
             "Hello there."

    receipt = %{descriptor | output_timing: :receipt}
    assert OutputTranscript.completed_text(output, 540, receipt) == nil
  end

  test "Gemini only uses supplied word offsets, never burst associations or untimed finals" do
    output = %{
      pending_text: "Quick brown fox",
      fragments: [],
      word_spans: [{"Quick", 0, 100}, {" brown", 120, 180}, {" fox", 180, 380}]
    }

    assert OutputTranscript.prefix(output, 150, :optional_word) == "Quick brown"
    assert OutputTranscript.prefix(%{output | word_spans: nil}, 150, :optional_word) == nil

    assert OutputTranscript.prefix(
             %{output | word_spans: nil, fragments: [{0, 100, "Quick"}]},
             150,
             :optional_word
           ) == nil

    assert OutputTranscript.prefix(%{output | word_spans: nil}, 150, :untimed_final) == nil
  end

  test "untimed finals and local bursts cannot borrow timings or a receipt" do
    output = %{
      pending_text: "Quick brown",
      fragments: [{0, 100, "Quick"}],
      word_spans: [{"Quick", 0, 100}, {" brown", 100, 300}]
    }

    for basis <- [:local_burst, :untimed_final, :untimed_control, nil, :unrecognized] do
      assert OutputTranscript.prefix(output, 150, basis) == nil
    end
  end

  test "local Morse words need the end of the played word" do
    output = %{fragments: [{110, 245, " brown"}, {0, 100, "Quick"}], pending_text: nil}
    assert OutputTranscript.prefix(output, 244, :local_word) == "Quick"
    assert OutputTranscript.prefix(output, 245, :local_word) == "Quick brown"
  end

  test "a provider receipt extending beyond playback must never be expanded" do
    output = %{fragments: [{0, 250, "One and two."}], pending_text: nil}
    assert OutputTranscript.prefix(output, 200, :receipt) == nil
    assert OutputTranscript.prefix(output, 250, :receipt) == "One and two."
  end
end
