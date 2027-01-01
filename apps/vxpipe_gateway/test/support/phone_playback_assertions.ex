defmodule Vxpipe.Gateway.PhonePlaybackAssertions do
  @moduledoc false

  import ExUnit.Assertions

  alias Vxpipe.AgentRuntime.{ModelResponse, TestDialogue}
  alias Vxpipe.CallEngine.{TestElevenLabsScribeTransport, TestTextToSpeechTransport}
  alias Vxpipe.Gateway.TestAudioTone

  def interrupt(plan, {speech, socket, voice}, evidence, idle) do
    [{room, _}] =
      Registry.lookup(
        Vxpipe.CallEngine.RoomRegistry,
        {plan.tenant_id, plan.room_id}
      )

    watch_phone_playback(room)
    phone = {socket, Membrane.Opus.Decoder.Native.create(16_000, 1)}

    # Consume the opening cue and its marks before checking conversation audio.
    drain_setup(phone)
    assert_silence(socket, System.monotonic_time(:millisecond) + idle)
    refute_received {:test_tts_control, ^voice, _}

    {provider, _} = phone_question(speech, "Do you offer gardening services?")

    {:ok, response} =
      ModelResponse.new(text: TestDialogue.speaker("Yes. We offer gardening services."))

    send(provider, {:test_agent_runtime_response, {:ok, response}})
    first = start_phone_sentence(voice, "Yes.", "first", 960)
    assert_phone_tone(phone, 300)

    TestTextToSpeechTransport.deliver_control(
      voice,
      ~s({"type":"SpeechMetadata","request_id":"req","speech_id":"first"})
    )

    second = start_phone_sentence(voice, "We offer gardening services.", "second", 9_600)
    refute first.output_id == second.output_id
    assert first.command_id == second.command_id
    assert_phone_tone(phone, 300)

    interrupt_phone_answer(speech, phone, voice, evidence)
    third = start_phone_sentence(voice, "Of course.", "third", 960, 2000)
    refute third.command_id == second.command_id
    assert_phone_tone(phone, 2000)

    TestTextToSpeechTransport.deliver_control(
      voice,
      ~s({"type":"SpeechMetadata","request_id":"req","speech_id":"third"})
    )

    assert_phone_usage(first, second, third)
    refute_received {:test_tts_transport_started, _, _}
    refute_received {:scribe_started, _}
  end

  defp phone_question(speech, text) do
    TestElevenLabsScribeTransport.deliver(speech, {:segment, text})
    TestElevenLabsScribeTransport.deliver(speech, {:partial, ""})
    assert_receive {:test_agent_runtime_stream, provider, request}, 3_000
    {provider, request}
  end

  defp interrupt_phone_answer(speech, {socket, _} = phone, voice, evidence) do
    question = "Do you service offices?"
    TestElevenLabsScribeTransport.deliver(speech, {:partial, question})
    await_phone_clear(phone, 10)
    assert_receive {:test_tts_control, ^voice, interrupt}, 2000

    assert %{"type" => "Interrupt", "playback_offset" => %{"value" => ms}} =
             JSON.decode!(interrupt)

    assert ms >= 40 and ms < 220

    # Inject a frame from the interrupted answer while the provider drains.
    send_phone_tone(voice, 960, 300)
    assert_silence(socket, System.monotonic_time(:millisecond) + 60)
    if evidence != :late, do: deliver_phone_receipt(voice, ms, evidence)
    {replacement, request} = phone_question(speech, question)
    if evidence == :late, do: deliver_phone_receipt(voice, ms, evidence)

    agent_history =
      for %{content: content} <- request.messages,
          {:ok, %{"agent_mode" => "speaker", "message" => message}} <- [JSON.decode(content)],
          do: message

    expected = if evidence == :aligned, do: "Yes. We offer gar", else: "Yes."
    assert agent_history == [expected, question]
    {:ok, answer} = ModelResponse.new(text: TestDialogue.speaker("Of course."))
    send(replacement, {:test_agent_runtime_response, {:ok, answer}})
  end

  defp assert_phone_usage(first, second, third) do
    assert is_binary(first.correlation_id)
    assert first.correlation_id == second.correlation_id
    refute second.correlation_id == third.correlation_id

    attempts =
      for {req, result, ms} <- [
            {first, :succeeded, 20},
            {second, :cancelled, 200},
            {third, :succeeded, 20}
          ] do
        assert_receive {:phone_usage, observations}, 2_000

        assert Enum.all?(
                 observations,
                 &(&1.outcome == result and &1.attribution.turn_id == req.correlation_id)
               )

        assert length(observations) == 2

        assert %{"input_characters" => String.length(req.text), "generated_audio_duration" => ms} ==
                 Map.new(observations, &{&1.measurement.component, &1.measurement.quantity})

        [attempt] = Enum.uniq(Enum.map(observations, & &1.attempt_id))
        attempt
      end

    assert length(Enum.uniq(attempts)) == 3
    refute_received {:phone_usage, _}
  end

  defp deliver_phone_receipt(voice, ms, evidence) do
    receipt = %{
      type: "SpeechInterrupted",
      request_id: "req",
      metadata: %{speech_id: "second"},
      audio_played_ms: ms
    }

    info =
      if evidence == :missing,
        do: receipt,
        else:
          Map.merge(receipt, %{text_spoken: "We offer gar", text_remaining: "dening services."})

    TestTextToSpeechTransport.deliver_control(voice, JSON.encode!(info))
  end

  defp watch_phone_playback(room) do
    owner = self()

    :ok =
      :sys.install(
        room,
        {make_ref(),
         fn
           state, {:in, {:vxpipe_tts_playback, _, request, :started}}, _ ->
             send(owner, {:phone_playback, request})
             state

           state,
           {:in,
            {:vxpipe_usage_observations, _, [%{capability: :text_to_speech} | _] = observations}},
           _ ->
             send(owner, {:phone_usage, observations})
             state

           state, _, _ ->
             state
         end, nil}
      )
  end

  defp start_phone_sentence(voice, text, id, samples, hz \\ 300) do
    assert_receive {:test_tts_control, ^voice, speak}, 2_000
    assert %{"type" => "Speak", "text" => ^text} = JSON.decode!(speak)
    assert_receive {:test_tts_control, ^voice, flush}, 2_000
    assert %{"type" => "Flush"} = JSON.decode!(flush)

    TestTextToSpeechTransport.deliver_control(
      voice,
      JSON.encode!(%{type: "SpeechStarted", request_id: "req", speech_id: id})
    )

    send_phone_tone(voice, samples, hz)
    assert_receive {:phone_playback, %{text: ^text} = request}, 2000
    request
  end

  defp send_phone_tone(voice, samples, hz) do
    tone =
      for i <- 1..samples,
          into: <<>>,
          do: <<round(12000 * :math.sin(2 * :math.pi() * i * hz / 48000))::signed-little-16>>

    audio = TestTextToSpeechTransport.deliver_audio_with_result(voice, tone)
    assert_receive {:test_tts_audio_result, ^audio, :ok}, 2_000
  end

  defp drain_setup({socket, decoder} = phone) do
    receive do
      {:test_phone_output, ^socket, packet} ->
        if JSON.decode!(packet)["event"] == "media", do: decode_phone_packet(decoder, packet)
        drain_setup(phone)
    after
      0 -> :ok
    end
  end

  defp assert_silence(socket, deadline) do
    receive do
      {:test_phone_output, ^socket, message} ->
        assert JSON.decode!(message)["event"] in ["mark", "clear"]
        assert_silence(socket, deadline)
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> :ok
    end
  end

  defp await_phone_clear({socket, decoder} = phone, frames_left) when frames_left >= 0 do
    assert_receive {:test_phone_output, ^socket, message}, 2_000

    case JSON.decode!(message)["event"] do
      "clear" ->
        :ok

      "media" ->
        decode_phone_packet(decoder, message)
        await_phone_clear(phone, frames_left - 1)

      "mark" ->
        await_phone_clear(phone, frames_left)
    end
  end

  defp assert_phone_tone({socket, decoder}, hz) do
    packet = next_phone_audio(socket)
    # Ignore the Opus encoder lookahead at the start of the frame.
    <<_::binary-size(320), pcm::binary-size(320)>> = decode_phone_packet(decoder, packet)
    assert TestAudioTone.tone?(pcm, hz, 16_000)
  end

  defp next_phone_audio(socket) do
    assert_receive {:test_phone_output, ^socket, packet}, 2_000

    case JSON.decode!(packet)["event"] do
      "media" -> packet
      "mark" -> next_phone_audio(socket)
      "clear" -> next_phone_audio(socket)
    end
  end

  defp decode_phone_packet(decoder, packet) do
    %{"media" => %{"payload" => payload}} = JSON.decode!(packet)
    Membrane.Opus.Decoder.Native.decode_packet(decoder, Base.decode64!(payload))
  end
end
