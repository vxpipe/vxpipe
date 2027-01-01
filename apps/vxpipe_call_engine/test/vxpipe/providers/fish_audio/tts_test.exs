defmodule Vxpipe.Providers.FishAudio.TTSTest do
  use ExUnit.Case, async: true
  alias Vxpipe.CallEngine.TestSpeechWireServer
  alias Vxpipe.CallEngine.Speech.{Audio, CapabilityTree, Event, Session}
  alias Vxpipe.Providers.FishAudio.{Protocol, TTS, TTSSession}

  test "streams PCM before finish on an authenticated binary websocket" do
    server = start_supervised!({TestSpeechWireServer, owner: self()})
    assert {:ok, config} = TTS.new(api_key: "synthetic-key", language: "es-MX")

    assert {:ok, descriptor} =
             Vxpipe.Providers.FishAudio.TTSSession.request_configuration(config)

    assert descriptor.format.sample_rate == 16_000
    refute inspect(config) =~ "synthetic-key"
    config = %{config | endpoint: TestSpeechWireServer.endpoint(server)}
    session = start_session(config)
    event(session, :ready)
    {:ok, %{ref: first} = handle} = Session.speak(session, "Una frase.")
    event(session, :input_submitted)
    assert_receive {:speech_wire_authorization, ["Bearer synthetic-key"]}, 1000
    assert_receive {:speech_wire_model, ["s2.1-pro"]}
    assert_receive {:speech_wire_connected, peer}

    assert %{
             "event" => "start",
             "request" => %{
               "text" => "",
               "format" => "pcm",
               "sample_rate" => 16_000,
               "language" => "es-MX",
               "reference_id" => "9a9cf47702da476aa4629e2506d4a857"
             }
           } = message(peer)

    assert %{"event" => "text", "text" => "Una frase."} = message(peer)
    assert %{"event" => "flush"} = message(peer)
    refute_receive {:speech_wire_frame, ^peer, :binary, _}, 20
    send(peer, {:send, [Protocol.frame(%{event: "audio", audio: Msgpax.Bin.new(<<1, 0>>)})]})

    assert_receive {:vxpipe_speech_audio, %Audio{request_ref: ^first, payload: <<1, 0>>} = pcm},
                   1000

    :ok = Session.ack_audio(session, pcm)
    assert %{"event" => "stop"} = message(peer)
    finish(peer)
    assert %{request_ref: ^first} = event(session, :completed)
    :ok = Session.settle_output(session, handle, 0)
    {:ok, %{ref: second}} = Session.speak(session, "Dos.")
    event(session, :input_submitted)
    assert %{"event" => "start"} = message(peer)
    assert %{"event" => "text", "text" => "Dos."} = message(peer)
    assert %{"event" => "flush"} = message(peer)
    # A peer can wait for stop before sending audio. Exercise the fallback
    # without waiting a real second, then check it sends stop only once.
    provider = Session.provider(session)
    send(provider, {:finish_text, first})
    send(provider, {:finish_text, second})
    assert %{"event" => "stop"} = message(peer)
    send(peer, {:send, [Protocol.frame(%{event: "audio", audio: Msgpax.Bin.new(<<2, 0>>)})]})
    assert_receive {:vxpipe_speech_audio, %Audio{request_ref: ^second} = next}, 1000
    :ok = Session.ack_audio(session, next)
    finish(peer)
    assert %{request_ref: ^second} = event(session, :completed)
    refute_received {:speech_wire_connected, _}
    refute_received {:speech_wire_frame, ^peer, :binary, _}
    assert :ok = Session.close(session)
    assert_receive {:speech_wire_terminated, ^peer, :remote}, 2_000
  end

  test "a pinned 24 kHz voice keeps the same request and playback format" do
    assert {:ok, config} = TTS.new(api_key: "fixture", sample_rate: 24_000)
    assert [%{request: %{sample_rate: 24_000}} | _] = TTS.messages(config, "Hello")

    assert {:ok, descriptor} =
             Vxpipe.Providers.FishAudio.TTSSession.request_configuration(config)

    assert descriptor.format.sample_rate == 24_000
  end

  test "offers only S2.1-Pro and rejects an explicit S1 selection" do
    assert [%{id: "s2.1-pro", default: true}] = TTS.models()
    assert {:error, :invalid_configuration} = TTS.new(api_key: "test", model: "s1")
  end

  test "rejects model fallback and malformed voice references" do
    assert {:error, :invalid_configuration} = TTS.new(api_key: "test", model: "unknown")
    assert {:error, :invalid_configuration} = TTS.new(api_key: "test", voice: "../private")
  end

  test "denied voice, malformed audio and failed upgrade return safe failures" do
    for response <- [:denied_voice, :early_finish, :string_audio, :truncated_pcm, :reject] do
      server =
        start_supervised!(
          {TestSpeechWireServer,
           owner: self(), response: if(response == :reject, do: :reject, else: :upgrade)}
        )

      {:ok, config} = TTS.new(api_key: "synthetic-key")
      config = %{config | endpoint: TestSpeechWireServer.endpoint(server)}

      session = start_session(config)

      unless response == :reject do
        event(session, :ready)
        assert {:ok, _} = Session.speak(session, "Hello")
        event(session, :input_submitted)
        assert_receive {:speech_wire_connected, peer}, 1000

        frame =
          case response do
            :early_finish -> %{event: "finish", reason: "stop"}
            :denied_voice -> %{event: "finish", reason: "error"}
            :string_audio -> %{event: "audio", audio: "text"}
            :truncated_pcm -> %{event: "audio", audio: Msgpax.Bin.new(<<1>>)}
          end

        send(peer, {:send, [Protocol.frame(frame)]})
      end

      assert_receive {:vxpipe_speech_closed, ^session, safe}, 1000
      assert safe in [:session_failed, :initialization_failed]
      refute_received {:vxpipe_speech_audio, _}
    end
  end

  test "cancelling with outstanding credit drains the old phrase on the same socket" do
    server = start_supervised!({TestSpeechWireServer, owner: self()})
    tree = start_supervised!({CapabilityTree, owner: self()})
    {:ok, config} = TTS.new(api_key: "synthetic-key")

    {:ok, session, :starting} =
      Session.start(CapabilityTree.scope(tree),
        provider: TTSSession,
        options: [],
        private: [config: %{config | endpoint: TestSpeechWireServer.endpoint(server)}]
      )

    assert_receive {:vxpipe_speech, %Event{kind: :ready} = ready}, 1000
    :ok = Session.ack(session, ready)
    {:ok, %{ref: first}} = Session.speak(session, "First")
    assert_receive {:speech_wire_connected, peer}, 1000
    assert_receive {:vxpipe_speech, %Event{kind: :input_submitted} = submitted}
    :ok = Session.ack(session, submitted)

    assert %{"event" => "start"} = message(peer)
    assert %{"event" => "text", "text" => "First"} = message(peer)
    assert %{"event" => "flush"} = message(peer)

    send(
      peer,
      {:send,
       [
         Protocol.frame(%{event: "audio", audio: Msgpax.Bin.new(<<1, 0>>)}),
         Protocol.frame(%{event: "audio", audio: Msgpax.Bin.new(<<2, 0>>)})
       ]}
    )

    assert_receive {:vxpipe_speech_audio, %Audio{request_ref: ^first, payload: <<1, 0>>}}, 1000
    {:ok, ticket} = Session.fence_output(session, first)
    {:ok, _} = Session.cancel(session, ticket, 0)
    assert %{"event" => "stop"} = message(peer)
    refute_receive {:vxpipe_speech, %Event{kind: :cancelled}}, 20
    finish(peer)
    assert_receive {:vxpipe_speech, %Event{kind: :cancelled} = cancelled}, 1000
    :ok = Session.ack(session, cancelled)
    {:ok, %{ref: second}} = Session.speak(session, "Second")
    assert %{"event" => "start"} = message(peer)
    assert %{"event" => "text", "text" => "Second"} = message(peer)
    assert %{"event" => "flush"} = message(peer)
    refute_received {:speech_wire_connected, _}
    assert_receive {:vxpipe_speech, %Event{kind: :input_submitted} = submitted}
    :ok = Session.ack(session, submitted)

    send(
      peer,
      {:send,
       [
         Protocol.frame(%{event: "audio", audio: Msgpax.Bin.new(<<3, 0>>)})
       ]}
    )

    assert_receive {:vxpipe_speech_audio, %Audio{request_ref: ^second, payload: <<3, 0>>} = pcm},
                   1000

    :ok = Session.ack_audio(session, pcm)
    assert %{"event" => "stop"} = message(peer)
    finish(peer)

    assert_receive {:vxpipe_speech, %Event{kind: :completed, request_ref: ^second} = completed},
                   1000

    :ok = Session.ack(session, completed)
    refute_received {:vxpipe_speech_audio, %Audio{request_ref: ^first}}
  end

  @tag :untimed_interruption
  test "credited partial playback retains measured usage and cannot invent a spoken word" do
    server = start_supervised!({TestSpeechWireServer, owner: self()})
    {:ok, config} = TTS.new(api_key: "fixture")
    session = start_session(%{config | endpoint: TestSpeechWireServer.endpoint(server)})
    event(session, :ready)
    assert_receive {:speech_wire_connected, peer}, 1000
    text = "One two."
    {:ok, %{ref: request}} = Session.speak(session, text)
    event(session, :input_submitted)
    assert %{"event" => "start"} = message(peer)
    assert %{"event" => "text", "text" => ^text} = message(peer)
    assert %{"event" => "flush"} = message(peer)
    pcm = :binary.copy(<<1, 0>>, 3200)
    send(peer, {:send, [Protocol.frame(%{event: "audio", audio: Msgpax.Bin.new(pcm)})]})

    assert_receive {:vxpipe_speech_audio, %Audio{request_ref: ^request, payload: ^pcm} = audio},
                   1000

    :ok = Session.ack_audio(session, audio)
    assert %{"event" => "stop"} = message(peer)
    {:ok, ticket} = Session.fence_output(session, request)
    assert {:error, :invalid_playback} = Session.cancel(session, ticket, 201)
    assert {:ok, playback} = Session.cancel(session, ticket, 100)
    assert playback.request_played_ms == 100
    finish(peer)
    assert %Event{request_ref: ^request, usage: usage} = event(session, :cancelled)
    assert usage.usage_identity.provider == :fish_audio
    assert usage.generated_bytes == 6400 and usage.input_characters == 8
    refute_received {:vxpipe_tts_timing, ^session, ^request, _}

    assert :no_cut =
             Vxpipe.CallEngine.Speech.PlaybackText.cut(nil, text, playback.request_played_ms)

    assert {:ok, ^playback} = Session.cancel(session, ticket, 100)
    refute_received {:vxpipe_speech, %Event{session: ^session, request_ref: ^request}}
    assert :ok = Session.close(session)
  end

  test "cancel before audio sends stop once and missing finish retires the stream" do
    server = start_supervised!({TestSpeechWireServer, owner: self()})
    {:ok, config} = TTS.new(api_key: "fixture")
    session = start_session(%{config | endpoint: TestSpeechWireServer.endpoint(server)})
    event(session, :ready)
    assert_receive {:speech_wire_connected, peer}, 1000
    {:ok, %{ref: request}} = Session.speak(session, "Hello")
    event(session, :input_submitted)
    assert %{"event" => "start"} = message(peer)
    assert %{"event" => "text"} = message(peer)
    assert %{"event" => "flush"} = message(peer)
    {:ok, ticket} = Session.fence_output(session, request)
    {:ok, _} = Session.cancel(session, ticket, 0)
    assert %{"event" => "stop"} = message(peer)
    provider = Session.provider(session)
    send(provider, {:finish_text, request})
    send(provider, {:cancel_timeout, request})
    assert_receive {:vxpipe_speech_closed, ^session, _}, 1000
    refute_received {:speech_wire_frame, ^peer, :binary, _}
    refute_received {:vxpipe_speech, %Event{kind: :cancelled}}
  end

  defp start_session(config) do
    tree = start_supervised!({CapabilityTree, owner: self()}, id: make_ref())

    {:ok, session, :starting} =
      Session.start(CapabilityTree.scope(tree),
        provider: TTSSession,
        options: TTS.settings(config),
        usage: true,
        private: [config: config]
      )

    session
  end

  defp event(session, kind) do
    assert_receive {:vxpipe_speech, %Event{session: ^session, kind: ^kind} = event}, 1000
    assert :ok = Session.ack(session, event)
    event
  end

  defp finish(peer), do: send(peer, {:send, [Protocol.frame(%{event: "finish", reason: "stop"})]})

  defp message(peer) do
    assert_receive {:speech_wire_frame, ^peer, :binary, bytes}, 1000
    Msgpax.unpack!(bytes)
  end
end
