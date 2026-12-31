defmodule Vxpipe.CallEngine.Speech.ClipTranscriptTest do
  use ExUnit.Case, async: true
  alias Vxpipe.CallEngine.Speech.ClipTranscript

  test "a repeated final cannot duplicate, replace or reorder a segment" do
    first = make_ref()
    second = make_ref()
    assert {:ok, transcript} = ClipTranscript.append(%ClipTranscript{}, first, "first")
    assert {:ok, transcript} = ClipTranscript.append(transcript, second, "second")
    assert {:ok, ^transcript} = ClipTranscript.append(transcript, first, "first")
    assert {:error, _} = ClipTranscript.append(transcript, first, "other")
    assert {:ok, "first second"} = ClipTranscript.finish(transcript)
    assert {:error, _} = ClipTranscript.finish(%ClipTranscript{})
    refute inspect(transcript) =~ "second"
  end

  test "the combined byte limit includes spaces" do
    text = :binary.copy("a", 65_534)
    {:ok, full} = ClipTranscript.append(%ClipTranscript{}, make_ref(), text)
    assert {:ok, exact} = ClipTranscript.append(full, make_ref(), "b")
    assert {:ok, output} = ClipTranscript.finish(exact)
    assert byte_size(output) == 65_536
    assert {:error, _} = ClipTranscript.append(full, make_ref(), "bc")
    assert {:error, _} = ClipTranscript.append(%ClipTranscript{}, make_ref(), "   ")
  end

  test "at most 64 distinct final turns fit, with idempotent repeats at capacity" do
    last = make_ref()

    turns =
      Enum.reduce(1..63, %ClipTranscript{}, fn _, acc ->
        {:ok, next} = ClipTranscript.append(acc, make_ref(), "word")
        next
      end)

    assert {:ok, full} = ClipTranscript.append(turns, last, "word")
    assert {:ok, ^full} = ClipTranscript.append(full, last, "word")
    assert {:error, _} = ClipTranscript.append(full, make_ref(), "word")
  end
end
