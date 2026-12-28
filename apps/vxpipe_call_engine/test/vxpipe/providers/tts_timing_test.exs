defmodule Vxpipe.Providers.TTSTimingTest do
  use ExUnit.Case, async: true

  alias Vxpipe.Providers.{Cartesia, ElevenLabs, Inworld, MiniMax, Soniox}
  alias Vxpipe.CallEngine.Speech.{ContextTTSSocket, PlaybackText}

  @audio "AQA="
  test "Cartesia word timings retain context and convert seconds" do
    assert {:ok, _} =
             frame(Cartesia.TTSSession, %{
               type: "timestamps",
               context_id: "one",
               word_timestamps: %{words: ["word"], start: [0.125], end: [0.25]}
             })

    assert_received {:vxpipe_tts_transport, _,
                     {:control, {:timing, "one", {:word, [{"word", 125, 250}]}}}}
  end

  test "a timed chunk sends evidence before credited audio, preserving provider origins" do
    for {provider, payload, expected} <- [
          {ElevenLabs.TTSSession,
           %{
             contextId: "one",
             audio: @audio,
             alignment: %{chars: ["a"], charStartTimesMs: [5], charDurationsMs: [10]}
           }, {:chunk, {:character, [{"a", 5, 15}]}}},
          {Soniox.TTSSession,
           %{
             stream_id: "one",
             audio: @audio,
             timestamps: %{
               characters: ["a"],
               character_start_times_seconds: [0.005],
               character_end_times_seconds: [0.015]
             }
           }, {:character, [{"a", 5, 15}]}},
          {Inworld.TTSSession,
           %{
             result: %{
               contextId: "one",
               audioChunk: %{
                 audioContent: @audio,
                 timestampInfo: %{
                   wordAlignment: %{
                     words: ["a"],
                     wordStartTimeSeconds: [0.005],
                     wordEndTimeSeconds: [0.015]
                   }
                 }
               }
             }
           }, {:flush, {:word, [{"a", 5, 15}]}}}
        ] do
      assert {:await, _, _} = frame(provider, payload)
      assert_receive {:vxpipe_tts_transport, _, first}
      assert first == {:control, {:timing, "one", expected}}
      assert_receive {:vxpipe_tts_transport, _, {:audio, _, {"one", <<1, 0>>}}}
    end
  end

  test "Inworld trailing word timings can arrive with an empty audio field" do
    payload = %{
      result: %{
        contextId: "one",
        audioChunk: %{
          audioContent: "",
          timestampInfo: %{
            wordAlignment: %{
              words: ["word"],
              wordStartTimeSeconds: [0.125],
              wordEndTimeSeconds: [0.25]
            }
          }
        }
      }
    }

    assert {:ok, _} = frame(Inworld.TTSSession, payload)

    assert_received {:vxpipe_tts_transport, _,
                     {:control, {:timing, "one", {:flush, {:word, [{"word", 125, 250}]}}}}}
  end

  test "ElevenLabs can align initialization or trailing whitespace beyond the source" do
    spans =
      Enum.with_index(String.graphemes(" Quick brown fox. "), fn token, i ->
        {token, i * 10, (i + 1) * 10}
      end)

    timing = PlaybackText.add(nil, {:character, spans})
    assert {:cut, "Quick brown", :character} = PlaybackText.cut(timing, "Quick brown fox.", 80)
    assert {:cut, "", :character} = PlaybackText.cut(timing, "Quick brown fox.", 10)
  end

  test "malformed optional arrays never lose valid audio" do
    assert {:await, _, _} =
             frame(ElevenLabs.TTSSession, %{
               contextId: "one",
               audio: @audio,
               alignment: %{chars: ["a"], charStartTimesMs: ["oops"], charDurationsMs: []}
             })

    assert_received {:vxpipe_tts_transport, _, {:audio, _, {"one", <<1, 0>>}}}
    refute_received {:vxpipe_tts_transport, _, {:control, _}}
  end

  test "MiniMax replaces cumulative subtitles before appending a new segment" do
    {:ok, config} = MiniMax.TTS.new(api_key: "fixture")

    assert %{subtitle_enable: true, subtitle_type: "word_streaming"} =
             MiniMax.TTS.start_message(config)

    timing =
      Enum.reduce([{0, "Quick", 0}, {0, "Quick", 10}, {6, "brown", 100}], nil, fn {offset, word,
                                                                                   start},
                                                                                  acc ->
        subtitle = %{
          text_begin: offset,
          timestamped_words: [%{word: word, time_begin: start, time_end: start + 50}]
        }

        body =
          JSON.encode!(%{event: "task_continued", data: %{audio: "0100", subtitle: subtitle}})

        assert {:ok, {:chunk, <<1, 0>>, false, evidence}} = MiniMax.TTSRequest.decode(body)
        PlaybackText.add(acc, evidence)
      end)

    assert {:cut, "", :word} = PlaybackText.cut(timing, "Quick brown fox", 5)
    assert {:cut, "Quick brown", :word} = PlaybackText.cut(timing, "Quick brown fox", 110)
  end

  defp frame(provider, message),
    do:
      ContextTTSSocket.handle_frame({:text, JSON.encode!(message)}, %{
        provider: provider,
        owner: self()
      })
end
