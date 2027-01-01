defmodule Vxpipe.Providers.Sarvam.TTSSessionTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Speech.{Audio, CapabilityTree, Event, Session}
  alias Vxpipe.CallEngine.TestSpeechWireServer
  alias Vxpipe.Providers.Sarvam.{TTS, TTSSession, Voices}

  test "an explicit 24 kHz selection preserves the wire rate and session format" do
    assert {:ok, config} = TTS.new(api_key: "fixture", sample_rate: 24_000)
    assert %{data: %{speech_sample_rate: "24000"}} = TTS.configuration(config)
    assert {:ok, descriptor} = TTSSession.request_configuration(config)
    assert descriptor.format.sample_rate == 24_000
  end

  test "catalog personas retain their exact ID and use case independently of locale" do
    assert {:ok, page} =
             Voices.list(
               %{model: "bulbul:v4-flash"},
               %{search: "", cursor: nil, filters: %{}},
               %{},
               []
             )

    assert page.total > 200
    assert length(page.voices) == 50

    assert {:ok, %{id: "simran_en_customer", description: "customer"}} =
             Voices.get(%{model: "bulbul:v4-flash"}, "simran_en_customer", %{}, [])

    assert {:error, :invalid_configuration} =
             TTS.new(api_key: "fixture", voice: "Simran_en_customer")
  end

  test "interruption drains to final and reuses the configured socket for the next phrase" do
    server = start_supervised!({TestSpeechWireServer, owner: self()})
    tree = start_supervised!({CapabilityTree, owner: self()})
    opts = [language: "or-IN", voice: "simran_en_customer"]
    assert {:ok, config} = TTS.new([api_key: "fixture"] ++ opts)

    assert %{url: url, headers: [{"api-subscription-key", "fixture"}]} =
             TTS.connection_options(config)

    assert %{scheme: "wss", host: "api.sarvam.ai", path: "/text-to-speech/ws", query: query} =
             URI.parse(url)

    assert URI.decode_query(query) == %{
             "model" => "bulbul:v4-flash",
             "send_completion_event" => "true"
           }

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: TTSSession,
               usage: true,
               options: opts,
               private: [config: %{config | endpoint: TestSpeechWireServer.endpoint(server)}]
             )

    event(session, :ready)
    assert {:ok, %{ref: first}} = Session.speak(session, "One")
    first_peer = utterance("One")
    event(session, :input_submitted)
    audio(first_peer)
    assert_receive {:vxpipe_speech_audio, %Audio{request_ref: ^first} = pending}
    assert pending.usage.generated_bytes == 2
    assert {:ok, ticket} = Session.fence_output(session, first)
    assert {:ok, _} = Session.cancel(session, ticket, 0)
    # Untagged audio must drain before the next utterance owns the wire.
    audio(first_peer)
    finish(first_peer)
    assert %{request_ref: ^first, usage: %{generated_bytes: 2}} = event(session, :cancelled)
    assert {:error, _} = Session.validate_audio(session, pending)
    assert {:ok, %{ref: second}} = Session.speak(session, "Two")
    peer = first_peer
    assert frame(peer) == %{"type" => "text", "data" => %{"text" => "Two"}}
    assert frame(peer) == %{"type" => "flush"}
    refute_received {:speech_wire_connected, _}
    refute_received {:vxpipe_speech_audio, _}
    event(session, :input_submitted)
    audio(peer)
    assert_receive {:vxpipe_speech_audio, %Audio{request_ref: ^second, payload: <<1, 0>>} = pcm}
    finish(peer)
    refute_receive {:vxpipe_speech, %Event{kind: :completed}}, 20
    assert :ok = Session.ack_audio(session, pcm)
    assert %{request_ref: ^second, usage: %{generated_bytes: 2}} = event(session, :completed)
    assert :ok = Session.close(session)
  end

  test "two completed phrases use one configuration and one socket" do
    server = start_supervised!({TestSpeechWireServer, owner: self()})
    tree = start_supervised!({CapabilityTree, owner: self()})
    {:ok, config} = TTS.new(api_key: "fixture")

    {:ok, session, :starting} =
      Session.start(CapabilityTree.scope(tree),
        provider: TTSSession,
        options: [],
        private: [config: %{config | endpoint: TestSpeechWireServer.endpoint(server)}]
      )

    event(session, :ready)
    assert_receive {:speech_wire_connected, peer}, 1000
    assert %{"type" => "config"} = frame(peer)
    provider = Session.provider(session)
    {_, identity} = :sys.get_state(provider).idle_timer
    send(provider, {:idle_keepalive, identity})
    assert frame(peer) == %{"type" => "ping"}

    for text <- ["One", "Two"] do
      {:ok, %{ref: ref} = handle} = Session.speak(session, text)
      event(session, :input_submitted)
      assert frame(peer) == %{"type" => "text", "data" => %{"text" => text}}
      assert frame(peer) == %{"type" => "flush"}
      previous = :sys.get_state(provider).receive_timer
      assert is_reference(previous)
      audio(peer)
      assert_receive {:vxpipe_speech_audio, %Audio{request_ref: ^ref} = audio}, 1000
      assert is_nil(:sys.get_state(provider).receive_timer)
      assert :ok = Session.ack_audio(session, audio)
      fresh = :sys.get_state(provider).receive_timer
      assert is_reference(fresh) and fresh != previous
      send(provider, {:timeout, previous, :provider_inactivity})
      finish(peer)
      assert %{request_ref: ^ref} = event(session, :completed)
      assert :ok = Session.settle_output(session, handle, 0)
      assert is_nil(:sys.get_state(provider).receive_timer)
      send(provider, {:timeout, fresh, :provider_inactivity})
    end

    refute_received {:speech_wire_connected, _}
    assert :ok = Session.close(session)
  end

  test "a silent provider times out before the request deadline" do
    server = start_supervised!({TestSpeechWireServer, owner: self()})
    tree = start_supervised!({CapabilityTree, owner: self()})
    {:ok, config} = TTS.new(api_key: "fixture")

    {:ok, session, :starting} =
      Session.start(CapabilityTree.scope(tree),
        provider: TTSSession,
        options: [],
        private: [config: %{config | endpoint: TestSpeechWireServer.endpoint(server)}]
      )

    event(session, :ready)
    {:ok, %{ref: _ref}} = Session.speak(session, "One")
    event(session, :input_submitted)
    provider = Session.provider(session)
    timer = :sys.get_state(provider).receive_timer
    assert Process.read_timer(timer) in 1..15_000
    send(provider, {:timeout, timer, :provider_inactivity})
    assert_receive {:vxpipe_speech_closed, ^session, _}, 1000
  end

  test "a missing final after cancellation retires the ambiguous stream" do
    server = start_supervised!({TestSpeechWireServer, owner: self()})
    tree = start_supervised!({CapabilityTree, owner: self()})
    {:ok, config} = TTS.new(api_key: "fixture")

    {:ok, session, :starting} =
      Session.start(CapabilityTree.scope(tree),
        provider: TTSSession,
        options: [],
        private: [config: %{config | endpoint: TestSpeechWireServer.endpoint(server)}]
      )

    event(session, :ready)
    {:ok, %{ref: ref}} = Session.speak(session, "One")
    event(session, :input_submitted)
    {:ok, ticket} = Session.fence_output(session, ref)
    {:ok, _} = Session.cancel(session, ticket, 0)
    send(Session.provider(session), {:cancel_timeout, ref})
    assert_receive {:vxpipe_speech_closed, ^session, _}, 1000
    refute_received {:vxpipe_speech, %Event{kind: :cancelled}}
  end

  test "long multilingual text travels once in ordered, bounded text messages and a final flush" do
    text = String.duplicate("अ", 2501)
    assert :ok = TTS.validate_text(text)

    assert [
             %{type: "text", data: %{text: first}},
             %{type: "text", data: %{text: second}},
             %{type: "flush"}
           ] = TTS.frames(text)

    assert String.length(first) == 2500
    assert first <> second == text
  end

  test "a denied synthesis socket leaves an independent recognizer usable" do
    alias Vxpipe.Providers.Sarvam.{STT, STTSession}
    reject = start_supervised!({TestSpeechWireServer, owner: self(), response: :reject})
    accept = start_supervised!({TestSpeechWireServer, owner: self()})
    tree = start_supervised!({CapabilityTree, owner: self()})
    assert {:ok, tts} = TTS.new(api_key: "fixture")
    assert {:ok, stt} = STT.new(api_key: "fixture")

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: STTSession,
               options: [],
               private: [config: %{stt | endpoint: TestSpeechWireServer.endpoint(accept)}]
             )

    assert_receive {:speech_wire_connected, peer}
    send(peer, {:send, [{:text, ~s({"event":"session.begin"})}]})
    event(session, :ready)

    assert {:ok, failed, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: TTSSession,
               options: [],
               private: [config: %{tts | endpoint: TestSpeechWireServer.endpoint(reject)}]
             )

    assert_receive {:vxpipe_speech_closed, ^failed, _}, 1000
    refute_received {:vxpipe_speech, %Event{session: ^failed, kind: :ready}}

    assert :ok = Session.push_audio(session, <<0, 0>>)
    assert frame(peer)["event"] == "audio_input"
  end

  defp event(session, kind) do
    assert_receive {:vxpipe_speech, %Event{session: ^session, kind: ^kind} = event}, 1000
    assert :ok = Session.ack(session, event)
    event
  end

  defp utterance(text) do
    assert_receive {:speech_wire_connected, peer}, 1000

    assert %{
             "type" => "config",
             "data" => %{
               "language_code" => "od-IN",
               "speaker" => "simran_en_customer",
               "output_audio_codec" => "linear16",
               "speech_sample_rate" => "16000"
             }
           } = frame(peer)

    assert frame(peer) == %{"type" => "text", "data" => %{"text" => text}}
    assert frame(peer) == %{"type" => "flush"}
    peer
  end

  defp frame(peer) do
    assert_receive {:speech_wire_frame, ^peer, :text, payload}, 1000
    JSON.decode!(payload)
  end

  defp finish(peer),
    do: send(peer, {:send, [text: JSON.encode!(%{type: "event", data: %{event_type: "final"}})]})

  defp audio(peer),
    do:
      send(
        peer,
        {:send,
         [
           {:text,
            JSON.encode!(%{type: "audio", data: %{audio: "AQA=", content_type: "audio/pcm"}})}
         ]}
      )
end
