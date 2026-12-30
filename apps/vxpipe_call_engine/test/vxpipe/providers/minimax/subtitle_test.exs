defmodule Vxpipe.Providers.MiniMax.SubtitleTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Speech.PlaybackText
  alias Vxpipe.Providers.MiniMax.TTSRequest

  @text "Quick brown fox"
  @tokens [
    {"Q", 42.666, 128},
    {"u", 128, 170.666},
    {"ick", 170.666, 256},
    {" ", 256, 298.666},
    {"brown", 298.666, 469.333},
    {" ", 469.333, 512},
    {"fo", 512, 768},
    {"x", 768, 896}
  ]

  test "numeric millisecond spans survive decoding and cumulative replacement" do
    first = Enum.take(@tokens, 5)

    assert {:ok, {:chunk, <<1, 0>>, false, {:cumulative, 0, {:word, ^first}} = partial}} =
             decode(first)

    assert {:ok, {:chunk, <<1, 0>>, false, {:cumulative, 0, {:word, @tokens}} = full}} =
             decode(@tokens)

    timing = nil |> PlaybackText.add(partial) |> PlaybackText.add(full)
    assert {:cut, "", :word} = PlaybackText.cut(timing, @text, 42)
    assert {:cut, "Quick", :word} = PlaybackText.cut(timing, @text, 43)
    assert {:cut, "Quick", :word} = PlaybackText.cut(timing, @text, 298)
    assert {:cut, "Quick brown", :word} = PlaybackText.cut(timing, @text, 299)
    assert {:cut, "Quick brown", :word} = PlaybackText.cut(timing, @text, 512)
    assert {:cut, @text, :word} = PlaybackText.cut(timing, @text, 513)
  end

  test "invalid optional timing cannot lose audio or credit the following word" do
    for invalid <- [
          {"brown", -0.5, 125},
          {"brown", "101", 125},
          {"brown", 101, nil},
          {"brown", 100, 3_600_000.1},
          {"", 100.5, 125}
        ] do
      assert {:ok, {:chunk, <<1, 0>>, false}} = decode([{"Quick", 0, 100}, invalid])
    end
  end

  defp decode(spans) do
    words =
      Enum.map(spans, fn {token, start, stop} ->
        %{word: token, time_begin: start, time_end: stop}
      end)

    %{
      event: "task_continued",
      data: %{audio: "0100", subtitle: %{text_begin: 0, timestamped_words: words}}
    }
    |> JSON.encode!()
    |> TTSRequest.decode()
  end
end
