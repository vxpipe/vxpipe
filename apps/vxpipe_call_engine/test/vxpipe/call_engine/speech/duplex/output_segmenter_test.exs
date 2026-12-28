defmodule Vxpipe.CallEngine.Speech.Duplex.OutputSegmenterTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Speech.Duplex.FixedOpening
  alias Vxpipe.CallEngine.Speech.Duplex.OutputSegmenter

  @loud 6_000
  @onset 500
  @silence 0
  @sample_rate 1_000
  @frame_ms 10

  describe "burst gating" do
    test "opens on an active frame and closes after the silence gap" do
      segmenter = new(gap_ms: 30)

      {segmenter, [open]} = push(segmenter, [@silence, @silence, @loud])
      assert {:open, output_ref} = open

      {segmenter, [audio]} = OutputSegmenter.admitted(segmenter, output_ref)
      assert {:audio, ^output_ref, pcm} = audio
      assert byte_size(pcm) == 3 * frame_bytes()

      {segmenter, events} = push(segmenter, [@silence, @silence])
      assert Enum.all?(events, &match?({:audio, ^output_ref, _}, &1))

      {_segmenter, events} = push(segmenter, [@silence])
      assert {:close, ^output_ref} = List.last(events)
    end

    test "keeps short pauses inside one burst" do
      segmenter = new(gap_ms: 100)

      {segmenter, [open]} = push(segmenter, [@loud])
      assert {:open, output_ref} = open
      {segmenter, _events} = OutputSegmenter.admitted(segmenter, output_ref)

      {segmenter, events} = push(segmenter, [@onset, @loud, @loud])
      assert Enum.all?(events, &match?({:audio, ^output_ref, _}, &1))
      assert OutputSegmenter.burst?(segmenter)
    end

    test "retains only the pre-roll window of silence before a burst" do
      segmenter = new(pre_roll_ms: 50, gap_ms: 20)

      {segmenter, []} = push(segmenter, List.duplicate(@silence, 10))
      {segmenter, [open]} = push(segmenter, [@loud])
      assert {:open, output_ref} = open

      {_segmenter, [audio]} = OutputSegmenter.admitted(segmenter, output_ref)
      assert {:audio, ^output_ref, pcm} = audio
      assert byte_size(pcm) == 6 * frame_bytes()
    end

    test "a quiet word onset below activation is replayed through the pre-roll" do
      segmenter = new(pre_roll_ms: 50, gap_ms: 20)

      {segmenter, [open]} = push(segmenter, [@onset, @loud])
      assert {:open, output_ref} = open

      {_segmenter, [audio]} = OutputSegmenter.admitted(segmenter, output_ref)
      assert {:audio, ^output_ref, pcm} = audio
      assert byte_size(pcm) == 2 * frame_bytes()
      assert :binary.part(pcm, 0, frame_bytes()) == frame(@onset)
    end

    test "fails explicitly when pre-admission buffering exceeds the receive buffer" do
      segmenter = new(buffer_ms: 30)

      {segmenter, [open]} = push(segmenter, [@loud])
      assert {:open, _output_ref} = open

      {segmenter, _events} = push(segmenter, [@loud, @loud])
      assert {:error, :buffer_overflow, _segmenter} = push(segmenter, [@loud])

      assert {:error, :buffer_overflow, _segmenter} =
               push(new(buffer_ms: 30), [@loud, @loud, @loud, @loud])
    end

    test "a complete burst arriving before admission retains its bounded audio" do
      segmenter = new(gap_ms: 20)
      {segmenter, events} = push(segmenter, [@loud, @silence, @silence])
      assert [{:open, output_ref}, {:close, closed_ref}] = events
      assert closed_ref == output_ref

      {_segmenter, [{:audio, ^output_ref, pcm}]} =
        OutputSegmenter.admitted(segmenter, output_ref)

      assert pcm == frame(@loud) <> frame(@silence) <> frame(@silence)
    end
  end

  describe "fragment alignment" do
    test "timed captions count only the leading frames that reached this output" do
      segmenter = new(pre_roll_ms: 20, gap_ms: 30)
      {segmenter, []} = OutputSegmenter.fragment(segmenter, fragment("One", 500, 510))

      {segmenter, [{:open, ref}, first]} =
        push(segmenter, [@silence, @silence, @silence, @loud, @loud])

      {segmenter, [{:audio, ^ref, pcm}]} = OutputSegmenter.admitted(segmenter, ref)
      assert pcm == frame(@silence) <> frame(@silence) <> frame(@loud) <> frame(@loud)
      assert first == {:transcript, ref, "One", 20, 30}
      {segmenter, _} = push(segmenter, [@loud])

      assert {_, [{:transcript, ^ref, " two", 30, 40}]} =
               OutputSegmenter.fragment(segmenter, fragment(" two", 510, 520))
    end

    test "an earlier caption cannot set the next burst's origin or inherit its pre-roll" do
      segmenter = new(gap_ms: 30)
      {segmenter, [{:open, first}]} = push(segmenter, [@silence, @loud, @loud])
      {segmenter, _} = OutputSegmenter.admitted(segmenter, first)
      {segmenter, _} = OutputSegmenter.fragment(segmenter, fragment("Thank", 100, 110))
      {segmenter, _} = push(segmenter, [@silence, @silence, @silence])
      {segmenter, [{:open, next}]} = push(segmenter, [@loud])

      assert {segmenter, [{:transcript, ^first, " you.", 20, 30}]} =
               OutputSegmenter.fragment(segmenter, fragment(" you.", 110, 120))

      # The earlier output ended at 150 including its closing silence. A
      # slightly early new timestamp in that gap can still start a new burst.
      assert {_, [{:transcript, ^next, "Bye.", 0, 20}]} =
               OutputSegmenter.fragment(segmenter, fragment("Bye.", 140, 160))
    end

    test "a quiet onset after silence still counts toward the first timed word" do
      {segmenter, [{:open, ref}]} = push(new([]), [@silence, @onset, @loud])

      assert {_, [{:transcript, ^ref, "Hello", 10, 30}]} =
               OutputSegmenter.fragment(segmenter, fragment("Hello", 0, 20))
    end

    test "an isolated noise before the quiet onset cannot shift the word into silence" do
      {segmenter, [{:open, ref}]} =
        push(new([]), [@onset, @silence, @silence, @onset, @loud])

      assert {_, [{:transcript, ^ref, "Hello", 30, 50}]} =
               OutputSegmenter.fragment(segmenter, fragment("Hello", 0, 20))
    end

    test "a fixed greeting keeps its verified text and fits the retained audio" do
      opening = FixedOpening.new(new(gap_ms: 20), "Hello")
      pcm = Enum.map_join([@silence, @silence, @loud, @silence, @silence], &frame/1)
      {:ok, opening} = FixedOpening.fragment(opening, fragment("Hello", 100, 150))
      assert {:verified, verified, ""} = FixedOpening.push_pcm(opening, pcm)
      assert verified.chunks == [pcm]
      assert verified.fragment == {"Hello", 20, 50}

      too_long = FixedOpening.new(new(gap_ms: 20), "Hello")
      {:ok, too_long} = FixedOpening.fragment(too_long, fragment("Hello", 100, 151))
      assert {:error, :session_failed} = FixedOpening.push_pcm(too_long, pcm)
    end

    test "several early captions align against one retained lead before admission" do
      {segmenter, []} = OutputSegmenter.fragment(new([]), fragment("One", 500, 510))
      {segmenter, []} = OutputSegmenter.fragment(segmenter, fragment(" two", 510, 520))
      {_, events} = push(segmenter, [@silence, @silence, @loud, @loud])

      assert [{:open, ref}, {:transcript, ref, "One", 20, 30}, {:transcript, ref, " two", 30, 40}] =
               events
    end

    test "a caption starting in the old speech stays there even if it ends in the closing gap" do
      {segmenter, [{:open, first}]} = push(new(gap_ms: 20), [@loud, @loud])
      {segmenter, _} = OutputSegmenter.fragment(segmenter, fragment("One", 100, 110))

      {segmenter, [{:close, ^first}, {:open, next}]} =
        push(segmenter, [@silence, @silence, @loud])

      assert {segmenter, [{:transcript, ^first, " two", 10, 30}]} =
               OutputSegmenter.fragment(segmenter, fragment(" two", 110, 130))

      assert {_, [{:transcript, ^next, "Three", 0, 10}]} =
               OutputSegmenter.fragment(segmenter, fragment("Three", 140, 150))
    end

    test "early deltas for an anchored reply wait for its PCM instead of using an old gap" do
      {segmenter, [{:open, first}]} = push(new(gap_ms: 40), [@loud, @loud])
      {segmenter, _} = OutputSegmenter.fragment(segmenter, fragment("Thanks.", 0, 20))

      {segmenter, [{:close, ^first}]} =
        OutputSegmenter.push_pcm(segmenter, :binary.copy(frame(@silence), 4), :idle)

      {segmenter, [{:open, next}]} = push(segmenter, [@loud])

      {segmenter, [{:transcript, ^next, "See", 0, 10}]} =
        OutputSegmenter.fragment(segmenter, fragment("See", 20, 30))

      assert {segmenter, []} = OutputSegmenter.fragment(segmenter, fragment(" you", 30, 40))
      assert {segmenter, []} = OutputSegmenter.fragment(segmenter, fragment(" later.", 40, 50))

      assert {_, [{:transcript, ^next, " you", 10, 20}, {:transcript, ^next, " later.", 20, 30}]} =
               push(segmenter, [@loud, @loud])
    end

    test "a caption wholly inside an earlier silent gap cannot anchor a new reply" do
      {segmenter, [{:open, first}]} = push(new(gap_ms: 20), [@loud, @loud])
      {segmenter, _} = OutputSegmenter.fragment(segmenter, fragment("One", 100, 110))

      {segmenter, [{:close, ^first}, {:open, next}]} =
        push(segmenter, [@silence, @silence, @loud])

      assert {segmenter, [{:dropped, " two"}]} =
               OutputSegmenter.fragment(segmenter, fragment(" two", 120, 130))

      assert {_, [{:transcript, ^next, "Bye.", 0, 10}]} =
               OutputSegmenter.fragment(segmenter, fragment("Bye.", 140, 150))
    end

    test "only the provider part of a mixed idle gap advances the previous time range" do
      {segmenter, [{:open, first}]} = push(new(gap_ms: 20), [@loud, @loud])
      {segmenter, _} = OutputSegmenter.fragment(segmenter, fragment("One", 100, 120))
      {segmenter, _} = push(segmenter, [@silence])

      {segmenter, [{:close, ^first}]} =
        OutputSegmenter.push_pcm(segmenter, frame(@silence), :idle)

      {segmenter, [{:open, next}]} = push(segmenter, [@loud])

      assert {segmenter, [{:dropped, "2"}]} =
               OutputSegmenter.fragment(segmenter, fragment("2", 120, 130))

      assert {_, [{:transcript, ^next, "3", 0, 10}]} =
               OutputSegmenter.fragment(segmenter, fragment("3", 130, 140))
    end

    test "punctuation at the end of old speech cannot anchor the new reply" do
      {segmenter, [{:open, first}]} = push(new(gap_ms: 20), [@loud, @loud])
      {segmenter, _} = OutputSegmenter.fragment(segmenter, fragment("Hi", 100, 120))

      {segmenter, [{:close, ^first}, {:open, next}]} =
        push(segmenter, [@silence, @silence, @loud])

      assert {segmenter, [{:transcript, ^first, ".", 20, 20}]} =
               OutputSegmenter.fragment(segmenter, fragment(".", 120, 120))

      assert {_, [{:transcript, ^next, "Bye.", 0, 10}]} =
               OutputSegmenter.fragment(segmenter, fragment("Bye.", 140, 150))
    end

    test "opening punctuation with no earlier match stays with the greeting" do
      opening = FixedOpening.new(new(gap_ms: 20), "¿Bien?")
      {:ok, opening} = FixedOpening.fragment(opening, fragment("¿", 50, 50))
      {:ok, opening} = FixedOpening.fragment(opening, fragment("Bien?", 50, 60))
      pcm = Enum.map_join([@loud, @silence, @silence], &frame/1)
      assert {:verified, verified, ""} = FixedOpening.push_pcm(opening, pcm)
      assert verified.fragment == {"¿Bien?", 0, 10}
    end

    test "a first-ever caption entirely before the next burst cannot anchor it" do
      {segmenter, [{:open, first}, {:close, first}, {:open, second}]} =
        push(new(gap_ms: 20), [@loud, @loud, @silence, @silence, @loud])

      assert {segmenter, [{:dropped, "Thanks."}]} =
               OutputSegmenter.fragment(segmenter, fragment("Thanks.", 0, 20))

      assert OutputSegmenter.dropped(segmenter) == 1

      assert {_, [{:transcript, ^second, "Bye.", 0, 10}]} =
               OutputSegmenter.fragment(segmenter, fragment("Bye.", 40, 50))
    end

    test "a gap padded by the idle timer cannot rule out the first available caption" do
      {segmenter, [{:open, first}]} =
        push(new(gap_ms: 20), [@silence, @silence, @loud, @loud])

      {segmenter, [{:close, ^first}]} =
        OutputSegmenter.push_pcm(segmenter, frame(@silence) <> frame(@silence), :idle)

      {segmenter, [{:open, second}]} = push(segmenter, [@loud])

      assert {segmenter, [{:dropped, "Old"}]} =
               OutputSegmenter.fragment(segmenter, fragment("Old", 20, 40))

      assert {_, [{:transcript, ^second, "Bye.", 0, 10}]} =
               OutputSegmenter.fragment(segmenter, fragment("Bye.", 35, 45))
    end

    test "the first fragment fixes the provider offset for the burst" do
      segmenter = new(gap_ms: 500)

      {segmenter, [open]} = push(segmenter, [@loud])
      assert {:open, output_ref} = open
      {segmenter, _events} = OutputSegmenter.admitted(segmenter, output_ref)
      {segmenter, _events} = push(segmenter, List.duplicate(@loud, 40))

      {segmenter, [first]} = OutputSegmenter.fragment(segmenter, fragment("Hi", 1_000, 1_100))
      assert {:transcript, ^output_ref, "Hi", 0, 100} = first

      {_segmenter, [second]} =
        OutputSegmenter.fragment(segmenter, fragment(" there", 1_100, 1_250))

      assert {:transcript, ^output_ref, " there", 100, 250} = second
    end

    test "a fragment whose audio already played attaches to the earlier output" do
      segmenter = new(gap_ms: 20)

      {segmenter, [open]} = push(segmenter, [@loud])
      assert {:open, output_ref} = open
      {segmenter, _events} = OutputSegmenter.admitted(segmenter, output_ref)

      {segmenter, [first]} = OutputSegmenter.fragment(segmenter, fragment("done", 1_000, 1_020))
      assert {:transcript, ^output_ref, "done", 0, 20} = first

      {segmenter, events} = push(segmenter, [@silence, @silence])
      assert {:close, ^output_ref} = List.last(events)

      {_segmenter, [late]} = OutputSegmenter.fragment(segmenter, fragment("late", 1_000, 1_010))
      assert {:transcript, ^output_ref, "late", 0, 10} = late
    end

    test "early fragments align when an entire burst arrives before admission" do
      segmenter = new(gap_ms: 20)
      {segmenter, []} = OutputSegmenter.fragment(segmenter, fragment("Hi", 100, 110))
      {segmenter, events} = push(segmenter, [@loud, @silence, @silence])

      assert [{:open, ref}, transcript, closed] = events
      assert {:transcript, ^ref, "Hi", 0, 10} = transcript
      assert {:close, ^ref} = closed
      assert {segmenter, [{:audio, ^ref, _pcm}]} = OutputSegmenter.admitted(segmenter, ref)

      assert {_segmenter, [{:transcript, ^ref, "!", 10, 20}]} =
               OutputSegmenter.fragment(segmenter, fragment("!", 110, 120))
    end

    test "a fragment at the end of a closed burst waits for the next burst" do
      segmenter = new(gap_ms: 20)
      {segmenter, []} = OutputSegmenter.fragment(segmenter, fragment("one", 100, 110))

      {segmenter, [{:open, first}, _, first_close]} =
        push(segmenter, [@loud, @silence, @silence])

      assert {:close, ^first} = first_close

      assert {segmenter, []} = OutputSegmenter.fragment(segmenter, fragment("two", 130, 140))

      {_segmenter, [{:open, second}, transcript, second_close]} =
        push(segmenter, [@loud, @silence, @silence])

      assert second != first
      assert {:close, ^second} = second_close
      assert {:transcript, ^second, "two", 0, 10} = transcript
    end

    test "drops and counts a fragment with no matching audio after the timeout" do
      segmenter = new(gap_ms: 100, fragment_timeout_ms: 20)

      {segmenter, [open]} = push(segmenter, [@loud])
      assert {:open, output_ref} = open
      {segmenter, _events} = OutputSegmenter.admitted(segmenter, output_ref)

      {segmenter, [first]} = OutputSegmenter.fragment(segmenter, fragment("base", 1_000, 1_020))
      assert {:transcript, ^output_ref, "base", 0, 20} = first

      {segmenter, []} = OutputSegmenter.fragment(segmenter, fragment("far", 9_000, 9_100))

      {segmenter, events} = push(segmenter, [@loud, @loud, @loud])
      assert Enum.any?(events, &match?({:dropped, "far"}, &1))
      assert OutputSegmenter.dropped(segmenter) == 1
    end
  end

  test "rejects malformed configuration" do
    assert {:error, :invalid_configuration} = OutputSegmenter.new(sample_rate: 0)
    assert {:error, :invalid_configuration} = OutputSegmenter.new(gap_ms: 0)
    assert {:error, :invalid_configuration} = OutputSegmenter.new(pre_roll_ms: -1)

    assert {:error, :invalid_configuration} =
             OutputSegmenter.new(
               sample_rate: @sample_rate,
               frame_ms: @frame_ms,
               silence_floor: 0,
               activation_threshold: 100,
               deactivation_threshold: 200
             )
  end

  defp new(options) do
    config = Keyword.merge([sample_rate: @sample_rate, frame_ms: @frame_ms], options)
    {:ok, segmenter} = OutputSegmenter.new(config)
    segmenter
  end

  # push/2 maps frame sample values to PCM; an empty list only re-checks held fragments.
  defp push(segmenter, frames) do
    pcm = frames |> Enum.map(&frame/1) |> IO.iodata_to_binary()
    OutputSegmenter.push_pcm(segmenter, pcm)
  end

  defp frame(value), do: :binary.copy(<<value::signed-little-16>>, frame_samples())

  defp frame_samples, do: div(@sample_rate * @frame_ms, 1_000)
  defp frame_bytes, do: frame_samples() * 2

  defp fragment(text, start_ms, end_ms),
    do: %{text: text, start_ms: start_ms, end_ms: end_ms}
end
