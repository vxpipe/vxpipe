defmodule Vxpipe.CallEngine.Capability.TextToSpeech.PartsTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Capability.TextToSpeech.Parts
  alias Vxpipe.Providers.{AssemblyAI, Deepgram, Google, MiniMax, Rime, Sarvam}

  test "retains a whole utterance up to each adapter's own boundary" do
    for {adapter, count} <- [
          {MiniMax.TTSSession, 1_000},
          {Google.TTSSession, 1_000},
          {Rime.TTSSession, 1_000},
          {AssemblyAI.TTSSession, 2_000},
          {Deepgram.TTSSession, 4_096},
          {Sarvam.TTSSession, 4_096}
        ] do
      text = String.duplicate("x", count)
      assert {:ok, [^text]} = Parts.split(text, adapter)
      assert {:ok, [^text, "y"]} = Parts.split(text <> "y", adapter)
    end
  end

  test "prefers whitespace or punctuation without normalizing the source" do
    for separator <- ["  ", "\r\n", "。"] do
      first = String.duplicate("x", 930) <> separator
      rest = String.duplicate("y", 140)
      assert {:ok, [^first, ^rest]} = Parts.split(first <> rest, Google.TTSSession)
    end
  end

  test "prefers a space to a later decimal point or dot in a hostname" do
    for {count, word} <- [{996, "3.14"}, {990, "example.com"}] do
      first = String.duplicate("x", count) <> " "
      rest = word <> " " <> String.duplicate("y", 20)
      assert {:ok, [^first, ^rest]} = Parts.split(first <> rest, Google.TTSSession)
    end
  end

  test "the remaining text stays together when it fits" do
    first = String.duplicate("x", 999) <> " "
    rest = String.duplicate("x", 699) <> " done"
    assert {:ok, [^first, ^rest]} = Parts.split(first <> rest, Google.TTSSession)
  end

  test "respects grapheme, byte and code point bounds independently" do
    for {adapter, grapheme, count} <- [
          {Google.TTSSession, "🇮🇳", 500},
          {AssemblyAI.TTSSession, "a\u0301", 1_000},
          {Google.TTSSession, "a\u0301", 1_000},
          {Sarvam.TTSSession, "界", 1_365}
        ] do
      full = String.duplicate(grapheme, count)
      assert {:ok, [^full, ^grapheme]} = Parts.split(full <> grapheme, adapter)
    end
  end

  test "successive long whitespace runs can borrow a character from the previous part" do
    text =
      String.duplicate("x", 1_000) <>
        String.duplicate(" ", 900) <>
        "b" <>
        String.duplicate(" ", 1_500) <> "c"

    assert {:ok, parts} = Parts.split(text, Google.TTSSession)
    assert Enum.join(parts) == text
    assert Enum.all?(parts, &(Google.TTS.validate_text(&1) == :ok))
  end

  test "redistributes whitespace and rejects indivisible or blank input before playback" do
    for text <- [
          String.duplicate("a", 1_000) <> " ",
          "a" <> String.duplicate(" ", 1_500) <> "b",
          String.duplicate(" ", 650) <> String.duplicate("b", 401),
          String.duplicate("a", 999) <> String.duplicate(" ", 1_500) <> "b"
        ] do
      assert {:ok, parts} = Parts.split(text, Google.TTSSession)
      assert Enum.join(parts) == text
      assert Enum.all?(parts, &(Google.TTS.validate_text(&1) == :ok))
    end

    for invalid <- [
          "",
          "  ",
          <<255>>,
          "valid " <> "x" <> String.duplicate("\u0301", 2_001),
          "a" <> String.duplicate(" ", 2_000) <> "b"
        ] do
      assert :error = Parts.split(invalid, Google.TTSSession)
    end
  end
end
