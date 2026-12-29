defmodule Vxpipe.Providers.ElevenLabs.TTSSessionTest do
  use ExUnit.Case, async: true
  @moduletag :capture_log

  alias Vxpipe.CallEngine.Speech.{Audio, CapabilityTree, Event, PlaybackText, Session}
  alias Vxpipe.CallEngine.TestTextToSpeechTransport
  alias Vxpipe.Providers.ElevenLabs.{TTS, TTSSession}

  @voice "JBFqnCBsd6RMkjVDRZzb"

  for model <- ~w(eleven_flash_v2_5 eleven_multilingual_v2) do
    @tag model: model
    test "#{model} drains an already closed context after a character-timed interruption", %{
      model: id
    } do
      {session, wire} = start_session(16_000, id)
      assert {:ok, %{ref: request}} = Session.speak(session, "One two")
      context = assert_open(wire, "One two")
      assert %Event{kind: :input_submitted, request_ref: ^request} = next_event(session)

      pcm = :binary.copy(<<1, 0>>, 3_200)

      payload =
        JSON.encode!(%{
          contextId: context,
          audio: Base.encode64(pcm),
          alignment: %{
            chars: String.graphemes("One two"),
            charStartTimesMs: [0, 20, 40, 60, 120, 140, 160],
            charDurationsMs: List.duplicate(20, 7)
          }
        })

      assert {:ok, {:timed, {:audio, ^context, ^pcm}, evidence}} = TTS.decode_frame(payload)
      TestTextToSpeechTransport.deliver_control(wire, {:timing, context, evidence})
      delivery = TestTextToSpeechTransport.deliver_audio_with_result(wire, {context, pcm})
      assert_receive {:vxpipe_tts_timing, ^session, ^request, {:character, _} = timing}, 1_000

      assert_receive {:vxpipe_speech_audio, %Audio{request_ref: ^request, payload: ^pcm} = audio},
                     1_000

      assert audio.usage.usage_identity.model == id
      assert :ok = Session.ack_audio(session, audio)
      assert_receive {:test_tts_audio_result, ^delivery, :ok}
      assert {:ok, ticket} = Session.fence_output(session, request)
      assert {:ok, playback} = Session.cancel(session, ticket, 80)
      assert playback.request_played_ms == 80

      assert {:cut, "One", :character} =
               PlaybackText.cut(
                 PlaybackText.add(nil, timing),
                 "One two",
                 playback.request_played_ms
               )

      TestTextToSpeechTransport.deliver_control(wire, {:timing, context, evidence})
      late = TestTextToSpeechTransport.deliver_audio_with_result(wire, {context, <<9, 0>>})
      assert_receive {:test_tts_audio_result, ^late, :ok}, 1_000
      assert {:error, :busy} = Session.speak(session, "Too early")
      refute_received {:vxpipe_speech, %Event{kind: :cancelled, request_ref: ^request}}
      refute_received {:vxpipe_speech_audio, %Audio{request_ref: ^request}}

      # Each request was already flushed and closed by assert_open. Do not send a second close.
      TestTextToSpeechTransport.deliver_control(wire, {:final, context})
      assert %Event{kind: :cancelled, request_ref: ^request, usage: usage} = next_event(session)
      assert usage.generated_bytes == 6_400 and usage.input_characters == 7
      refute_received {:test_tts_control, ^wire, _}

      assert {:ok, %{ref: replacement}} = Session.speak(session, "Next")
      active = assert_open(wire, "Next")
      refute active == context
      assert %Event{kind: :input_submitted, request_ref: ^replacement} = next_event(session)
      TestTextToSpeechTransport.deliver_control(wire, {:timing, context, evidence})
      complete_utterance(session, wire, replacement, active, <<2, 0>>)
      refute_received {:vxpipe_tts_timing, ^session, _, _}
      assert :ok = Session.close(session)
    end
  end

  test "reuses one transport across two utterances with per-utterance completion" do
    {session, wire} = start_session()
    assert {:ok, %{ref: first} = handle} = Session.speak(session, "Hello")
    first_context = assert_open(wire, "Hello")
    assert %Event{kind: :input_submitted, request_ref: ^first} = next_event(session)

    complete_utterance(session, wire, first, first_context, <<1, 0, 2, 0>>)
    assert :ok = Session.settle_output(session, handle, 1)

    assert {:ok, %{ref: second} = _handle} = Session.speak(session, "Again")
    second_context = assert_open(wire, "Again")
    refute second_context == first_context
    assert %Event{kind: :input_submitted, request_ref: ^second} = next_event(session)

    complete_utterance(session, wire, second, second_context, <<3, 0>>)

    refute_receive {:test_tts_transport_started, _, _}, 20
  end

  test "cancellation ends the utterance without ending the transport" do
    {session, wire} = start_session()
    assert {:ok, %{ref: request}} = Session.speak(session, "First")
    context = assert_open(wire, "First")
    assert %Event{kind: :input_submitted} = next_event(session)

    assert {:ok, ticket} = Session.fence_output(session, request)
    assert {:ok, _playback} = Session.cancel(session, ticket, 0)

    wire_ref = TestTextToSpeechTransport.deliver_audio_with_result(wire, {context, <<1, 0>>})
    assert_receive {:test_tts_audio_result, ^wire_ref, :ok}
    refute_receive {:vxpipe_speech_audio, %Audio{request_ref: ^request}}, 20

    TestTextToSpeechTransport.deliver_control(wire, {:final, context})
    assert %Event{kind: :cancelled, request_ref: ^request} = next_event(session)

    assert {:ok, %{ref: _replacement} = _handle} = Session.speak(session, "Second")
    replacement_context = assert_open(wire, "Second")
    refute replacement_context == context
  end

  test "stale frames from a finished context cannot leak into the next utterance" do
    {session, wire} = start_session()
    assert {:ok, %{ref: first} = handle} = Session.speak(session, "Hello")
    first_context = assert_open(wire, "Hello")
    assert %Event{kind: :input_submitted, request_ref: ^first} = next_event(session)
    complete_utterance(session, wire, first, first_context, <<1, 0>>)
    assert :ok = Session.settle_output(session, handle, 1)

    assert {:ok, %{ref: second} = _handle} = Session.speak(session, "Again")
    second_context = assert_open(wire, "Again")
    assert %Event{kind: :input_submitted, request_ref: ^second} = next_event(session)

    stale_ref =
      TestTextToSpeechTransport.deliver_audio_with_result(wire, {first_context, <<9, 0>>})

    assert_receive {:test_tts_audio_result, ^stale_ref, :ok}
    refute_receive {:vxpipe_speech_audio, %Audio{payload: <<9, 0>>}}, 20

    TestTextToSpeechTransport.deliver_control(wire, {:final, first_context})
    refute_receive {:vxpipe_speech, %Event{kind: :completed}}, 20
    refute_receive {:vxpipe_speech, %Event{kind: :cancelled}}, 20

    complete_utterance(session, wire, second, second_context, <<3, 0>>)
  end

  test "connection loss fails the session closed without replay" do
    {session, wire} = start_session()
    assert {:ok, %{ref: request}} = Session.speak(session, "Hello")
    assert_open(wire, "Hello")
    assert %Event{kind: :input_submitted, request_ref: ^request} = next_event(session)

    provider = Session.provider(session)
    monitor = Process.monitor(provider)
    TestTextToSpeechTransport.disconnect(wire, :connection_lost)
    assert_receive {:DOWN, ^monitor, :process, ^provider, _reason}, 1_000
    assert_receive {:vxpipe_speech_closed, ^session, :session_failed}, 1_000
    refute_receive {:vxpipe_speech, %Event{kind: :completed, request_ref: ^request}}, 20
  end

  test "a synthesis deadline retires a stalled allocation without a false completion" do
    {session, wire} = start_session()
    assert {:ok, %{ref: request}} = Session.speak(session, "Stalled")
    assert_open(wire, "Stalled")
    assert %Event{kind: :input_submitted, request_ref: ^request} = next_event(session)
    provider = Session.provider(session)
    monitor = Process.monitor(provider)
    send(provider, {:request_timeout, request})
    assert_receive {:DOWN, ^monitor, :process, ^provider, _reason}, 1_000
    assert_receive {:vxpipe_speech_closed, ^session, :session_failed}, 1_000
    refute_receive {:vxpipe_speech, %Event{kind: :completed, request_ref: ^request}}, 20
  end

  test "direct close finishes the socket without dropping the goodbye" do
    {session, wire} = start_session()
    provider = Session.provider(session)
    assert :ok = TTSSession.close(provider)
    assert_control(wire, %{"close_socket" => true})
    assert_receive {:test_tts_transport_closed, ^wire}, 1_000
  end

  for rate <- [16_000, 24_000] do
    @tag rate: rate
    test "a burst at #{rate} Hz has at most half a second of audio per credit", %{rate: rate} do
      {session, wire} = start_session(rate)
      assert {:ok, %{ref: request}} = Session.speak(session, "Long sentence")
      context = assert_open(wire, "Long sentence")
      assert %Event{kind: :input_submitted} = next_event(session)
      pcm = for i <- 1..32_768, into: <<>>, do: <<i::little-16>>
      ref = TestTextToSpeechTransport.deliver_audio_with_result(wire, {context, pcm})
      TestTextToSpeechTransport.deliver_control(wire, {:final, context})

      chunks =
        for _ <- 1..ceil(byte_size(pcm) / rate) do
          assert_receive {:vxpipe_speech_audio, %Audio{request_ref: ^request} = audio}, 1_000
          assert byte_size(audio.payload) <= rate
          refute_received {:test_tts_audio_result, ^ref, :ok}
          refute_received {:vxpipe_speech, %Event{kind: :completed}}
          assert :ok = Session.validate_audio(session, audio)
          assert :ok = Session.ack_audio(session, audio)
          audio.payload
        end

      assert IO.iodata_to_binary(chunks) == pcm
      assert_receive {:test_tts_audio_result, ^ref, :ok}, 1_000
      assert %Event{kind: :completed, request_ref: ^request} = next_event(session)
    end
  end

  test "capability close tears down the owned transport" do
    {session, wire} = start_session()
    monitor = Process.monitor(wire)
    assert :ok = Session.close(session)
    assert_receive {:DOWN, ^monitor, :process, ^wire, _reason}, 1_000
  end

  defp complete_utterance(session, wire, request, context, pcm) do
    wire_ref = TestTextToSpeechTransport.deliver_audio_with_result(wire, {context, pcm})

    assert_receive {:vxpipe_speech_audio,
                    %Audio{session: ^session, request_ref: ^request, payload: ^pcm} = audio}

    assert :ok = Session.validate_audio(session, audio)
    TestTextToSpeechTransport.deliver_control(wire, {:final, context})
    refute_receive {:vxpipe_speech, %Event{kind: :completed}}, 20
    assert :ok = Session.ack_audio(session, audio)
    assert_receive {:test_tts_audio_result, ^wire_ref, :ok}
    assert %Event{kind: :completed, request_ref: ^request} = next_event(session)
  end

  defp start_session(rate \\ 16_000, model \\ "eleven_flash_v2_5") do
    tree = start_supervised!({CapabilityTree, owner: self()})

    assert {:ok, config} =
             TTS.new(
               api_key: "synthetic-elevenlabs",
               model: model,
               voice: @voice,
               sample_rate: rate
             )

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: TTSSession,
               options: [model: model, voice: @voice, sample_rate: rate],
               usage: true,
               private: [
                 config: config,
                 wire_module: TestTextToSpeechTransport,
                 wire_options: [observer: self()]
               ]
             )

    assert_receive {:test_tts_transport_started, wire, connection}, 1_000
    assert URI.decode_query(URI.parse(connection.url).query)["output_format"] == "pcm_#{rate}"
    assert %Event{kind: :ready, readiness: :initialized} = next_event(session)
    assert {:ok, descriptor} = Session.describe(session)
    assert descriptor.format.sample_rate == rate
    {session, wire}
  end

  defp assert_open(wire, text) do
    assert_receive {:test_tts_control, ^wire, init}, 500
    assert %{"text" => " ", "context_id" => context} = JSON.decode!(init)
    assert_receive {:test_tts_control, ^wire, body}, 500
    assert %{"text" => ^text, "context_id" => ^context} = JSON.decode!(body)
    assert_control(wire, %{"context_id" => context, "flush" => true})
    assert_control(wire, %{"context_id" => context, "close_context" => true})
    context
  end

  defp assert_control(wire, expected) do
    assert_receive {:test_tts_control, ^wire, payload}, 500
    assert JSON.decode!(payload) == expected
  end

  defp next_event(session) do
    assert_receive {:vxpipe_speech, %Event{session: ^session} = event}, 1_000
    assert :ok = Session.ack(session, event)
    event
  end
end
