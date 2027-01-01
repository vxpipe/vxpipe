defmodule Vxpipe.CallEngine.Speech.PlaybackTextTest do
  use ExUnit.Case, async: true
  alias Vxpipe.CallEngine.Speech.PlaybackText

  @text "Quick brown fox"
  @words [{"Quick", 0, 200}, {"brown", 300, 500}, {"fox", 600, 800}]

  test "revised cumulative onsets complete only a started word and preserve punctuation" do
    early = {:cumulative, 0, {:word, [{"Qu", 5, 15}]}}
    pieces = [{"Qu", 10, 30}, {"ick", 30, 50}, {" ", 55, 60}, {"brown", 60, 90}]
    revision = {:cumulative, 0, {:word, pieces}}
    timing = nil |> PlaybackText.add(early) |> PlaybackText.add(revision)

    assert {:cut, "", :word} = PlaybackText.cut(timing, @text, 10)
    assert {:cut, "Quick", :word} = PlaybackText.cut(timing, @text, 11)
    assert {:cut, "Quick", :word} = PlaybackText.cut(timing, @text, 60)
    assert {:cut, "Quick brown", :word} = PlaybackText.cut(timing, @text, 61)
    assert :no_cut = PlaybackText.cut(timing, "Quick red fox", 11)

    punctuated = PlaybackText.add(nil, {:cumulative, 0, {:word, [{"Qu", 0, 10}]}})
    assert {:cut, "Quick,", :word} = PlaybackText.cut(punctuated, "Quick, brown", 1)
    assert {:cut, "Quick", :word} = PlaybackText.cut(punctuated, "Quick red", 1)
  end

  test "separately timed connectors cannot shorten a started word or start the next word" do
    for {first, connector, ending} <- [
          {"don", "’", "t"},
          {"can", "'", "t"},
          {"well", "-", "known"}
        ] do
      word = first <> connector <> ending
      spans = [{first, 0, 10}, {connector, 10, 20}, {ending, 20, 30}]
      timing = PlaybackText.add(nil, {:cumulative, 0, {:word, spans}})

      for ms <- [1, 11, 21] do
        assert {:cut, ^word, :word} = PlaybackText.cut(timing, word <> " next", ms)
      end
    end

    quoted = PlaybackText.add(nil, {:cumulative, 0, {:word, [{"'", 0, 10}]}})
    assert {:cut, "'", :word} = PlaybackText.cut(quoted, "'next'", 1)

    spaced = PlaybackText.add(nil, {:cumulative, 0, {:word, [{"go -", 0, 10}]}})
    assert {:cut, "go -", :word} = PlaybackText.cut(spaced, "go - next", 1)
  end

  test "a started contraction keeps its ending and a timed separator keeps punctuation" do
    parts = [{"don", 0, 30}, {"’t", 30, 60}]
    timing = PlaybackText.add(nil, {:cumulative, 0, {:word, parts}})
    assert {:cut, "don’t", :word} = PlaybackText.cut(timing, "don’t go", 10)

    separated = PlaybackText.add(nil, {:cumulative, 0, {:word, [{"Hello ", 0, 10}]}})
    assert {:cut, "Hello ?", :word} = PlaybackText.cut(separated, "Hello ? Next", 5)
  end

  test "cumulative word completion respects scripts and leaves ordinary word evidence alone" do
    chinese = PlaybackText.add(nil, {:cumulative, 0, {:word, [{"你", 0, 40}]}})
    assert {:cut, "你", :word} = PlaybackText.cut(chinese, "你好", 1)

    ordinary = PlaybackText.add(nil, {:word, [{"Qu", 0, 40}]})
    assert {:cut, "Qu", :word} = PlaybackText.cut(ordinary, @text, 1)
  end

  test "the provider's timed word can include attached punctuation" do
    words = PlaybackText.add(nil, {:word, [{"Really?—Yes.", 0, 240}, {"OK", 240, 400}]})
    assert {:cut, "Really?—Yes.", :word} = PlaybackText.cut(words, "Really?—Yes. OK", 20)
  end

  test "expanding a timed character stops at punctuation even in the same script" do
    for {text, first} <- [
          {"أجل؟نعم؟ربما؟", "أجل"},
          {"हां।नहीं।बिलकुल", "हां"},
          {"ממש׃כן׃לא", "ממש"}
        ] do
      chars = PlaybackText.add(nil, {:character, [{String.first(text), 0, 100}]})
      assert {:cut, ^first, :character} = PlaybackText.cut(chars, text, 20)
    end
  end

  test "a provider receipt cuts the active part only and keeps confirmed speech on unknown playback" do
    alias Vxpipe.CallEngine.Capability.TextToSpeech.Interruption
    ref = make_ref()
    request = %{text: "Hello. Quick brown"}

    current = %{
      handle: %{ref: ref},
      request: request,
      prefix_bytes: 7,
      utterance: %{text: "Quick brown"},
      timing: PlaybackText.add(nil, {:receipt, "Quick", "brown"}),
      receipt_pending?: false
    }

    cancellation = %{
      interrupted: [{request, 120}],
      played_ms: 20,
      playback_known?: true,
      discarded?: false
    }

    assert [{^request, 120, {:cut, "Hello. Quick", :receipt}}] =
             Interruption.segments(current, cancellation)

    assert [{^request, 120, {:cut, "Hello.", :playback}}] =
             Interruption.segments(current, %{cancellation | playback_known?: false})

    current = %{current | receipt_pending?: true}

    assert [{^request, 120, {:pending, ^ref, {:cut, "Hello.", :playback}}}] =
             Interruption.segments(current, cancellation)

    Interruption.terminal(%{current: current, cancellation: cancellation, owner: self()})
    assert_received {:vxpipe_tts_receipt, _, ^ref, {:cut, "Hello. Quick", :receipt}}
  end

  test "an untimed part boundary does not confirm half a word or erase a complete CJK grapheme" do
    alias Vxpipe.CallEngine.Capability.TextToSpeech.Interruption

    for {prefix, next, expected} <- [{"Hello. unfin", "ished", "Hello."}, {"世界", "你好", "世界"}] do
      request = %{text: prefix <> next}

      current = %{
        request: request,
        prefix_bytes: byte_size(prefix),
        utterance: %{text: next},
        timing: nil,
        receipt_pending?: false
      }

      cancellation = %{interrupted: [{request, 120}], played_ms: 0, playback_known?: true}

      assert [{^request, 120, {:cut, ^expected, :playback}}] =
               Interruption.segments(current, cancellation)
    end
  end

  test "a boundary before a connector keeps contractions and hyphenated words whole" do
    assert PlaybackText.confirmed_prefix("Yes, don", "’t wait") == "Yes,"
    assert PlaybackText.confirmed_prefix("I said part", "-time") == "I said"
    assert PlaybackText.confirmed_prefix("I said part", "- ") == "I said part"
    assert PlaybackText.confirmed_prefix("Hello á", "b") == "Hello"
  end

  test "cutting a partial word never slices a joiner or its grapheme" do
    for {prefix, next} <- [{"OK a\u200D", "b"}, {"OK می\u200C", "روم"}] do
      confirmed = PlaybackText.confirmed_prefix(prefix, next)
      assert String.valid?(confirmed)
      assert confirmed == "OK"
    end
  end

  test "an active part cannot confirm a word ending in the unsent part" do
    alias Vxpipe.CallEngine.Capability.TextToSpeech.Interruption
    request = %{text: "Hello. unfinished"}
    active = "Hello. unfin"

    current = %{
      request: request,
      prefix_bytes: 0,
      utterance: %{text: active},
      receipt_pending?: false,
      timing: PlaybackText.add(nil, {:receipt, active, ""})
    }

    cancellation = %{interrupted: [{request, 120}], played_ms: 120, playback_known?: true}

    assert [{^request, 120, {:cut, "Hello.", :receipt}}] =
             Interruption.segments(current, cancellation)
  end

  test "a late empty receipt does not turn an unfinished word into a confirmed prefix" do
    alias Vxpipe.CallEngine.Capability.TextToSpeech.Interruption
    ref = make_ref()
    request = %{text: "Hello. unfinished"}

    current = %{
      handle: %{ref: ref},
      request: request,
      prefix_bytes: 12,
      utterance: %{text: "ished"},
      receipt_pending?: true,
      timing: PlaybackText.add(nil, {:receipt, "", "ished"})
    }

    cancellation = %{played_ms: 0, discarded?: false}
    Interruption.terminal(%{current: current, cancellation: cancellation, owner: self()})
    assert_received {:vxpipe_tts_receipt, _, ^ref, {:cut, "Hello.", :playback}}
  end

  test "failure after accepted cancellation settles a pending prefix before retiring the renderer" do
    alias Vxpipe.CallEngine.Capability.TextToSpeech
    ref = make_ref()
    session = make_ref()

    current = %{
      handle: %{ref: ref},
      request: %{text: "Hello. Quick"},
      prefix_bytes: 7,
      utterance: %{text: "Quick"},
      receipt_pending?: true,
      timing: nil,
      usage: nil
    }

    state = %{
      owner: self(),
      provider: Vxpipe.Providers.Deepgram.TTSSession,
      session: session,
      current: current,
      cancellation: %{accepted?: true, discarded?: false, played_ms: 0}
    }

    assert {:stop, :provider_failed, _} =
             TextToSpeech.handle_info({:vxpipe_speech_closed, session, :closed}, state)

    assert_received {:vxpipe_tts_receipt, _, ^ref, {:cut, "Hello.", :playback}}
    assert_received {:vxpipe_tts_unavailable, _, :provider_failed}
    refute_received {:vxpipe_tts_partial, _, _, _}
  end

  test "a retired sink turn cannot confirm silence" do
    alias Vxpipe.CallEngine.Capability.TextToSpeech.Interruption
    timing = PlaybackText.add(nil, {:word, @words})
    current = %{timing: timing, receipt_pending?: false}
    request = %{text: @text}
    cancellation = %{interrupted: [{request, 0}], playback_known?: false}
    assert Interruption.segments(current, cancellation) == [{request, 0}]

    assert Interruption.segments(current, %{cancellation | playback_known?: true}) == [
             {request, 0, {:cut, "", :word}}
           ]
  end

  test "receipt, word, character, estimated word, then no edit" do
    timing = PlaybackText.add(nil, {:estimated_word, @words})
    assert {:cut, "Quick", :estimated_word} = PlaybackText.cut(timing, @text, 300)

    chars =
      PlaybackText.add(
        timing,
        {:character, [{"Quick ", 0, 180}, {"b", 200, 220}, {"ro", 230, 300}]}
      )

    assert {:cut, "Quick brown", :character} = PlaybackText.cut(chars, @text, 250)
    words = PlaybackText.add(chars, {:word, @words})
    assert {:cut, "Quick", :word} = PlaybackText.cut(words, @text, 250)
    split = PlaybackText.add(words, {:receipt, "Quick brown", " fox"})
    assert {:cut, "Quick brown", :receipt} = PlaybackText.cut(split, @text, 250)

    assert {:cut, "Quick", :word} =
             PlaybackText.cut(PlaybackText.add(words, {:receipt, "wrong", " fox"}), @text, 250)

    assert :no_cut = PlaybackText.cut(words, @text, :unknown)
    assert :no_cut = PlaybackText.cut(nil, @text, 100)
    assert {:cut, "", :word} = PlaybackText.cut(words, @text, 0)
    assert {:cut, "Quick brown", :word} = PlaybackText.cut(words, @text, 301)
    refute inspect(words) =~ "Quick"
  end

  test "match source in order, keep punctuation, never guess through normalization or a shifted clock" do
    timing = PlaybackText.add(nil, {:word, @words})
    assert {:cut, "Quick,  brown!", :word} = PlaybackText.cut(timing, "Quick,  brown! fox", 502)
    assert :no_cut = PlaybackText.cut(timing, "Quick red fox", 402)

    assert :no_cut =
             PlaybackText.cut(PlaybackText.add(nil, {:word, [{"two", 10, 50}]}), "2 dogs", 20)

    assert :no_cut =
             PlaybackText.cut(PlaybackText.add(timing, {:word, [{"tail", 0, 10}]}), @text, 200)

    assert :no_cut =
             PlaybackText.cut(PlaybackText.add(nil, {:word, [{"Quick", 10, 0}]}), @text, 200)

    assert :no_cut =
             PlaybackText.cut(PlaybackText.add(nil, {:word, [{"Quick", "0", 2}]}), @text, 200)

    assert :no_cut =
             PlaybackText.cut(
               PlaybackText.add(nil, {:word, List.duplicate({"x", 0, 1}, 65537)}),
               "x",
               2
             )
  end

  test "fragment starts survive leading whitespace and words are not expanded through hyphens between spaces" do
    timing = PlaybackText.add(nil, {:character, [{" Quick bro", 0, 100}]})
    assert {:cut, " Quick brown", :character} = PlaybackText.cut(timing, " Quick brown fox", 10)
    timing = PlaybackText.add(nil, {:character, [{"Q", 0, 100}]})
    assert {:cut, "Quick", :character} = PlaybackText.cut(timing, "Quick- fox", 10)
  end

  test "a started word rounds to its boundary in spaced scripts and never splits a grapheme" do
    for {first, source, prefix} <- [
          {"م", "مرحبا بالعالم", "مرحبا"},
          {"न", "नमस्ते दुनिया", "नमस्ते"},
          {"안", "안녕 친구", "안녕"},
          {"👩", "👩🏽‍🚀 waves", "👩🏽‍🚀"}
        ] do
      timing = PlaybackText.add(nil, {:character, [{first, 0, 20}]})
      assert {:cut, ^prefix, :character} = PlaybackText.cut(timing, source, 5)
    end
  end

  test "character rounding respects graphemes and does not expand unsegmented scripts" do
    chars = PlaybackText.add(nil, {:character, [{"你", 0, 5}, {"好", 5, 15}]})
    assert {:cut, "你", :character} = PlaybackText.cut(chars, "你好朋友", 5)
    chars = PlaybackText.add(nil, {:character, [{"é", 0, 5}, {"l", 5, 15}]})
    assert {:cut, "élan", :character} = PlaybackText.cut(chars, "élan vital", 2)
  end
end
