defmodule Vxpipe.Providers.Cartesia.SonicPlaybackTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Speech.{Audio, CapabilityTree, Event, PlaybackText, Session}
  alias Vxpipe.CallEngine.TestTextToSpeechTransport, as: Wire
  alias Vxpipe.Providers.Cartesia.{TTS, TTSSession}

  @voice "db6b0ed5-d5d3-463d-ae85-518a07d3c2b4"

  for model <- ~w(sonic-3 sonic-3.5 sonic-3.6 sonic-3.6-2026-08-27) do
    @tag model: model
    test "#{model} credits the first word and ignores cancelled frames during replacement", %{
      model: id
    } do
      {session, wire} = start_session(id)
      {first, context} = speak(session, wire, id, "One two")
      timestamps(wire, context)
      assert_receive {:vxpipe_tts_timing, ^session, ^first, {:word, _} = timing}, 1000

      pcm = :binary.copy(<<1, 0>>, 3_200)
      credit(session, wire, first, context, pcm)
      assert {:ok, ticket} = Session.fence_output(session, first)
      assert {:ok, playback} = Session.cancel(session, ticket, 100)
      assert playback.request_played_ms == 100

      assert {:cut, "One", :word} =
               PlaybackText.cut(
                 PlaybackText.add(nil, timing),
                 "One two",
                 playback.request_played_ms
               )

      assert_receive {:test_tts_control, ^wire, payload}, 1000
      assert JSON.decode!(payload) == %{"context_id" => context, "cancel" => true}
      Wire.deliver_control(wire, {:final, context})
      assert %Event{request_ref: ^first, usage: usage} = event(session, :cancelled)
      assert usage.generated_bytes == 6_400
      assert usage.input_characters == 7
      assert usage.usage_identity.model == id
      assert {:ok, ^playback} = Session.cancel(session, ticket, 100)

      {second, current} = speak(session, wire, id, "Next")
      refute first == second or context == current
      timestamps(wire, context)
      stale = Wire.deliver_audio_with_result(wire, {context, <<9, 0>>})
      assert_receive {:test_tts_audio_result, ^stale, :ok}, 1000
      Wire.deliver_control(wire, {:final, context})
      credit(session, wire, second, current, <<2, 0>>)
      Wire.deliver_control(wire, {:final, current})
      assert %Event{request_ref: ^second, usage: replacement} = event(session, :completed)
      assert replacement.generated_bytes == 2
      refute_received {:vxpipe_speech_audio, %Audio{session: ^session}}
      refute_received {:vxpipe_tts_timing, ^session, _, _}
      refute_received {:vxpipe_speech, %Event{session: ^session}}
      ref = Process.monitor(wire)
      assert :ok = Session.close(session)
      assert_receive {:DOWN, ^ref, :process, ^wire, _}, 1000
    end
  end

  defp start_session(id) do
    tree = start_supervised!({CapabilityTree, owner: self()})
    options = [model: id, voice: @voice, sample_rate: 16_000]
    assert {:ok, config} = TTS.new([api_key: "fixture"] ++ options)

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: TTSSession,
               options: options,
               usage: true,
               private: [config: config, wire_module: Wire, wire_options: [observer: self()]]
             )

    assert_receive {:test_tts_transport_started, wire, _}, 1000
    event(session, :ready)
    {session, wire}
  end

  defp speak(session, wire, id, text) do
    assert {:ok, %{ref: request}} = Session.speak(session, text)
    assert_receive {:test_tts_control, ^wire, payload}, 1000

    assert %{
             "model_id" => ^id,
             "transcript" => ^text,
             "context_id" => context,
             "add_timestamps" => true,
             "voice" => %{"id" => @voice}
           } = JSON.decode!(payload)

    assert %Event{request_ref: ^request} = event(session, :input_submitted)
    {request, context}
  end

  defp timestamps(wire, context) do
    message = %{
      type: "timestamps",
      context_id: context,
      word_timestamps: %{words: ["One", "two"], start: [0, 0.125], end: [0.09, 0.2]}
    }

    assert {:ok, {:timing, ^context, _} = frame} = TTS.decode_frame(JSON.encode!(message))
    Wire.deliver_control(wire, frame)
  end

  defp credit(session, wire, ref, id, pcm) do
    request = Wire.deliver_audio_with_result(wire, {id, pcm})
    assert_receive {:vxpipe_speech_audio, %Audio{request_ref: ^ref, payload: ^pcm} = audio}, 1000
    assert :ok = Session.validate_audio(session, audio)
    assert :ok = Session.ack_audio(session, audio)
    assert_receive {:test_tts_audio_result, ^request, :ok}, 1000
  end

  defp event(session, kind) do
    assert_receive {:vxpipe_speech, %Event{session: ^session, kind: ^kind} = event}, 1000
    assert :ok = Session.ack(session, event)
    event
  end
end
