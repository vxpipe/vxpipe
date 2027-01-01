defmodule Vxpipe.Providers.MiniMax.TTSRequestTest do
  use ExUnit.Case, async: true
  alias Vxpipe.CallEngine.TestSpeechWireServer

  alias Vxpipe.CallEngine.Speech.{
    Audio,
    CapabilityTree,
    ConversationLanguages,
    Event,
    PlaybackText,
    Session
  }

  alias Vxpipe.Providers.MiniMax.{TTS, TTSRequest}

  test "one supported preference controls boost independently of the saved voice" do
    for {tags, boost} <- [
          {[], "auto"},
          {["am"], "auto"},
          {["am", "fr-CA", "en"], "French"},
          {["cmn-Hans-CN"], "Chinese"},
          {["yue"], "Chinese,Yue"}
        ] do
      hints = ConversationLanguages.resolve(tags, :tts, "minimax", "speech-2.8-turbo")
      {:ok, config} = TTS.new(api_key: "synthetic", language: List.first(hints))
      assert TTS.start_message(config).language_boost == boost
      assert TTS.start_message(config).voice_setting.voice_id == "English_expressive_narrator"
    end
  end

  test "one task streams repeated phrases and waits for each flush before completing" do
    {session, wire} = ready_session()

    for text <- [String.duplicate("A", 300), "Another phrase."] do
      {:ok, %{ref: ref} = handle} = Session.speak(session, text)
      assert %{request_ref: ^ref} = event(session, :input_submitted)
      assert %{"event" => "task_continue", "text" => ^text} = frame(wire)
      assert %{"event" => "task_flush"} = frame(wire)
      push(wire, %{event: "sentence_start"})
      pcm = :binary.copy(<<250, 0>>, 80_000)

      push(wire, %{
        event: "task_continued",
        data: %{audio: Base.encode16(pcm)},
        extra_info: %{audio_sample_rate: 16000},
        is_final: false
      })

      assert collect_pcm(session, ref, byte_size(pcm), []) == pcm
      push(wire, %{event: "task_continued", is_final: true})
      push(wire, %{event: "sentence_end"})
      refute_receive {:vxpipe_speech, %Event{kind: :completed}}, 20
      push(wire, %{event: "task_flushed"})
      assert %{request_ref: ^ref} = event(session, :completed)
      assert :ok = Session.settle_output(session, handle, 0)
      push(wire, %{event: "sentence_end"})
      refute_receive {:vxpipe_speech_closed, ^session, _}, 50
    end

    refute_received {:speech_wire_connected, _}
    assert :ok = Session.close(session)
    assert %{"event" => "task_finish"} = frame(wire)
  end

  test "cancel receipt before flush cannot release the old request early" do
    {session, wire} = ready_session()
    {:ok, %{ref: first}} = Session.speak(session, "First.")
    event(session, :input_submitted)
    assert %{"event" => "task_continue"} = frame(wire)
    assert %{"event" => "task_flush"} = frame(wire)
    push(wire, %{event: "task_continued", data: %{audio: "0100"}})
    assert_receive {:vxpipe_speech_audio, %Audio{request_ref: ^first}}, 1000
    {:ok, ticket} = Session.fence_output(session, first)
    {:ok, _} = Session.cancel(session, ticket, 0)
    assert %{"event" => "task_cancel"} = frame(wire)
    push(wire, %{event: "task_canceled"})
    refute_receive {:vxpipe_speech, %Event{kind: :cancelled}}, 50
    push(wire, %{event: "task_flushed"})
    assert %{request_ref: ^first} = event(session, :cancelled)
    assert {:ok, _} = Session.speak(session, "Second.")
    assert %{"event" => "task_continue", "text" => "Second."} = frame(wire)
    assert :ok = Session.close(session)
  end

  test "cancel waits for its own acknowledgement and drops remaining audio on the same socket" do
    {session, wire} = ready_session()
    {:ok, %{ref: first}} = Session.speak(session, "First.")
    event(session, :input_submitted)
    assert %{"event" => "task_continue"} = frame(wire)
    assert %{"event" => "task_flush"} = frame(wire)
    push(wire, %{event: "task_continued", data: %{audio: "0100"}})
    assert_receive {:vxpipe_speech_audio, %Audio{request_ref: ^first} = pending}, 1000
    {:ok, ticket} = Session.fence_output(session, first)
    {:ok, _} = Session.cancel(session, ticket, 0)
    assert %{"event" => "task_cancel"} = frame(wire)
    push(wire, %{event: "task_continued", data: %{audio: "0200"}, is_final: true})
    push(wire, %{event: "task_flushed"})
    refute_receive {:vxpipe_speech, %Event{kind: :cancelled}}, 20
    push(wire, %{event: "task_canceled"})
    assert %{request_ref: ^first} = event(session, :cancelled)
    assert {:error, _} = Session.validate_audio(session, pending)
    {:ok, %{ref: second}} = Session.speak(session, "Second.")
    event(session, :input_submitted)
    assert %{"event" => "task_continue", "text" => "Second."} = frame(wire)
    assert %{"event" => "task_flush"} = frame(wire)
    push(wire, %{event: "task_continued", data: %{audio: "0300"}, is_final: true})

    assert_receive {:vxpipe_speech_audio,
                    %Audio{request_ref: ^second, payload: <<3, 0>>} = current},
                   1000

    assert :ok = Session.ack_audio(session, current)
    push(wire, %{event: "task_flushed"})
    assert %{request_ref: ^second} = event(session, :completed)
    refute_received {:vxpipe_speech_audio, _}
    refute_received {:speech_wire_connected, _}
    assert :ok = Session.close(session)
  end

  @tag :timed_interruption
  test "streaming word updates precede their PCM and survive cancellation while audio drains" do
    {session, wire} = ready_session()
    text = "Quick brown fox"
    assert {:ok, %{ref: ref}} = Session.speak(session, text)
    event(session, :input_submitted)
    assert %{"event" => "task_continue", "text" => ^text} = frame(wire)
    assert %{"event" => "task_flush"} = frame(wire)

    words = [
      %{word: "Qu", time_begin: 0.0, time_end: 30},
      %{word: "ick", time_begin: 30, time_end: 60.5},
      %{word: " ", time_begin: 60.5, time_end: 80.75},
      %{word: "brown", time_begin: 80.75, time_end: 130},
      %{word: "fox", time_begin: 150, time_end: 200}
    ]

    pcm = :binary.copy(<<50, 0>>, 1600)

    timing =
      Enum.reduce([Enum.take(words, 1), words], nil, fn current, acc ->
        subtitle = %{text_begin: 0, timestamped_words: current}

        push(wire, %{
          event: "task_continued",
          data: %{audio: Base.encode16(pcm), subtitle: subtitle},
          is_final: false
        })

        assert_receive {:vxpipe_tts_timing, ^session, ^ref, update}, 2000

        assert_receive {:vxpipe_speech_audio,
                        %Audio{session: ^session, request_ref: ^ref, payload: ^pcm} = audio},
                       2000

        :ok = Session.ack_audio(session, audio)
        PlaybackText.add(acc, update)
      end)

    push(wire, %{event: "task_continued", is_final: true})
    push(wire, %{event: "task_flushed"})
    assert_receive {:vxpipe_speech, %Event{session: ^session, kind: :completed} = event}, 2000
    :ok = Session.ack(session, event)
    assert event.request_ref == ref
    assert event.usage.usage_identity.provider == :minimax
    assert event.usage.usage_identity.model == "speech-2.8-turbo"
    assert event.usage.generated_bytes == 6_400
    assert event.usage.input_characters == 15
    {:ok, ticket} = Session.fence_output(session, ref)
    assert {:error, :invalid_playback} = Session.cancel(session, ticket, 201)
    assert {:ok, %{request_played_ms: 81} = playback} = Session.cancel(session, ticket, 81)
    assert {:cut, "Quick", :word} = PlaybackText.cut(timing, text, 1)
    assert {:cut, "Quick", :word} = PlaybackText.cut(timing, text, 80)

    assert {:cut, "Quick brown", :word} =
             PlaybackText.cut(timing, text, playback.request_played_ms)

    :ok = Session.close(session)
    refute_received {:vxpipe_speech, %Event{session: ^session, request_ref: ^ref}}
  end

  test "malformed hex, unaligned PCM and application failures stay value-free" do
    for message <- [
          %{event: "task_continued", data: %{audio: "00xz"}},
          %{event: "task_continued", data: %{audio: "00"}},
          %{event: "task_finished", base_resp: %{status_code: 1008, status_msg: "private"}}
        ] do
      assert {:error, :provider_failure} = TTSRequest.decode(JSON.encode!(message))
    end
  end

  test "accepts the documented continuation example without event and verifies reported PCM metadata" do
    body = %{
      data: %{audio: "0200"},
      is_final: true,
      extra_info: %{audio_format: "pcm", audio_sample_rate: 24000, audio_channel: 1}
    }

    for {options, rate} <- [{[], 16_000}, {[sample_rate: 24_000], 24_000}] do
      assert {:ok, config} = TTS.new([api_key: "fixture"] ++ options)
      assert TTS.start_message(config).audio_setting.sample_rate == rate
      assert {:ok, descriptor} = Vxpipe.Providers.MiniMax.TTSSession.configure(options)
      assert descriptor.format.sample_rate == rate
    end

    assert {:ok, {:chunk, <<2, 0>>, true}} = TTSRequest.decode(JSON.encode!(body))

    assert {:error, :provider_failure} = TTSRequest.decode(JSON.encode!(body), 16_000)

    for info <- [%{audio_format: "mp3"}, %{audio_sample_rate: 32000}, %{audio_channel: 2}] do
      assert {:error, :provider_failure} =
               TTSRequest.decode(
                 JSON.encode!(Map.merge(body, %{event: "task_continued", extra_info: info}))
               )
    end
  end

  test "an unacknowledged connection times out and closes the socket without submitting text" do
    {session, wire} = start_session()
    provider = Session.provider(session)
    send(provider, {:setup_timeout, :sys.get_state(provider).wire})
    assert_receive {:vxpipe_speech_closed, ^session, _}, 1000
    assert_receive {:speech_wire_closed, ^wire}, 1000
    refute_received {:speech_wire_frame, ^wire, :text, _}
  end

  defp start_session do
    server = start_supervised!({TestSpeechWireServer, owner: self()})
    tree = start_supervised!({CapabilityTree, owner: self()})
    {:ok, config} = TTS.new(api_key: "fixture")
    config = %{config | endpoint: TestSpeechWireServer.endpoint(server)}

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: Vxpipe.Providers.MiniMax.TTSSession,
               options: TTS.settings(config),
               usage: true,
               private: [config: config]
             )

    assert_receive {:speech_wire_connected, wire}, 2000
    {session, wire}
  end

  defp ready_session do
    {session, wire} = start_session()
    push(wire, %{event: "connected_success"})

    assert %{
             "event" => "task_start",
             "subtitle_type" => "word_streaming",
             "subtitle_enable" => true,
             "audio_setting" => %{"channel" => 1, "format" => "pcm", "sample_rate" => 16000}
           } = frame(wire)

    refute_received {:vxpipe_speech, %Event{kind: :ready}}
    push(wire, %{event: "task_started"})
    assert %{readiness: :provider_acknowledged} = event(session, :ready)
    {session, wire}
  end

  defp event(session, kind) do
    assert_receive {:vxpipe_speech, %Event{session: ^session, kind: ^kind} = event}, 2000
    :ok = Session.ack(session, event)
    event
  end

  defp collect_pcm(_, _, 0, acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp collect_pcm(session, ref, remaining, acc) do
    assert_receive {:vxpipe_speech_audio, %Audio{request_ref: ^ref, payload: chunk} = audio}, 1000
    assert byte_size(chunk) in 2..3200
    :ok = Session.ack_audio(session, audio)
    collect_pcm(session, ref, remaining - byte_size(chunk), [chunk | acc])
  end

  defp push(wire, message), do: send(wire, {:send, [text: JSON.encode!(message)]})

  defp frame(wire) do
    assert_receive {:speech_wire_frame, ^wire, :text, body}, 1000
    JSON.decode!(body)
  end
end
