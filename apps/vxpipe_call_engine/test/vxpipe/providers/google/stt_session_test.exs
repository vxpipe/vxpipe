defmodule Vxpipe.Providers.Google.STTSessionTest do
  use ExUnit.Case, async: true
  @moduletag :capture_log

  alias Vxpipe.CallEngine.Speech.{CapabilityTree, Event, Session}
  alias Vxpipe.CallEngine.TestGoogleSTTTransport
  alias Vxpipe.Providers.Google.{STT, STTSession}

  test "setup acknowledgement gates audio and correlated provider turns" do
    {session, wire} = start_session()
    assert_control(wire, %{"setup" => %{"model" => "models/gemini-3.5-transcribe-live"}})
    refute_receive {:vxpipe_speech, %Event{kind: :ready}}, 20
    TestGoogleSTTTransport.deliver(wire, ~s({"setupComplete":{}}))
    assert %Event{kind: :ready, readiness: :provider_acknowledged} = next_event(session)

    assert :ok = Session.push_audio(session, <<1, 0, 2, 0>>)
    assert_receive {:test_google_stt_audio, ^wire, <<1, 0, 2, 0>>}

    TestGoogleSTTTransport.deliver(wire, ~s({"voiceActivity":{"type":"ACTIVITY_START"}}))
    assert %Event{kind: :speech_started, turn_ref: turn} = next_event(session)

    TestGoogleSTTTransport.deliver(
      wire,
      ~s({"serverContent":{"interimInputTranscription":{"text":"hello"}}})
    )

    assert %Event{kind: :transcript, turn_ref: ^turn, text: "hello"} = next_event(session)
    TestGoogleSTTTransport.deliver(wire, ~s({"voiceActivity":{"type":"ACTIVITY_END"}}))
    refute_receive {:vxpipe_speech, %Event{kind: :turn_ended}}, 20

    TestGoogleSTTTransport.deliver(
      wire,
      ~s({"serverContent":{"inputTranscription":{"text":"hello there"}}})
    )

    assert %Event{
             kind: :turn_ended,
             turn_ref: ^turn,
             text: "hello there",
             endpointing: :provider_semantic
           } = next_event(session)
  end

  test "late final transcription stays with the previous ended turn" do
    {session, wire} = start_session()
    assert_control(wire, %{"setup" => %{"model" => "models/gemini-3.5-transcribe-live"}})
    TestGoogleSTTTransport.deliver(wire, ~s({"setupComplete":{}}))
    assert %Event{kind: :ready} = next_event(session)
    TestGoogleSTTTransport.deliver(wire, ~s({"voiceActivity":{"type":"ACTIVITY_START"}}))
    assert %Event{kind: :speech_started, turn_ref: first} = next_event(session)
    TestGoogleSTTTransport.deliver(wire, ~s({"voiceActivity":{"type":"ACTIVITY_END"}}))
    TestGoogleSTTTransport.deliver(wire, ~s({"voiceActivity":{"type":"ACTIVITY_START"}}))
    assert %Event{kind: :speech_started, turn_ref: second} = next_event(session)

    TestGoogleSTTTransport.deliver(
      wire,
      ~s({"serverContent":{"inputTranscription":{"text":"first"}}})
    )

    assert %Event{kind: :turn_ended, turn_ref: ^first, text: "first"} = next_event(session)
    TestGoogleSTTTransport.deliver(wire, ~s({"voiceActivity":{"type":"ACTIVITY_END"}}))

    TestGoogleSTTTransport.deliver(
      wire,
      ~s({"serverContent":{"inputTranscription":{"text":"second"}}})
    )

    assert %Event{kind: :turn_ended, turn_ref: ^second, text: "second"} = next_event(session)
  end

  test "transport loss retires only the scoped allocation" do
    {session, wire} = start_session()
    assert_control(wire, %{"setup" => %{"model" => "models/gemini-3.5-transcribe-live"}})
    TestGoogleSTTTransport.deliver(wire, ~s({"setupComplete":{}}))
    assert %Event{kind: :ready} = next_event(session)
    TestGoogleSTTTransport.disconnect(wire)
    assert_receive {:vxpipe_speech_closed, ^session, :session_failed}, 1_000
  end

  test "active socket crash retires its scoped allocation" do
    {session, wire} = start_session()
    assert_control(wire, %{"setup" => %{"model" => "models/gemini-3.5-transcribe-live"}})
    TestGoogleSTTTransport.deliver(wire, ~s({"setupComplete":{}}))
    assert %Event{kind: :ready} = next_event(session)
    GenServer.stop(wire, :simulated_connection_failure)
    assert_receive {:vxpipe_speech_closed, ^session, :session_failed}, 1_000
  end

  test "renewal waits for the old turn and closes its socket before the next handshake" do
    {session, first} = ready_session()
    provider = Session.provider(session)
    monitor = Process.monitor(first)
    TestGoogleSTTTransport.deliver(first, ~s({"voiceActivity":{"type":"ACTIVITY_START"}}))
    assert %Event{kind: :speech_started, turn_ref: turn} = next_event(session)
    send(provider, {:renew, first})
    _ = :sys.get_state(provider)
    refute_received {:test_google_stt_started, _, _}
    assert :ok = Session.push_audio(session, <<1, 0>>)
    assert_receive {:test_google_stt_audio, ^first, <<1, 0>>}

    TestGoogleSTTTransport.deliver(first, ~s({"voiceActivity":{"type":"ACTIVITY_END"}}))
    _ = :sys.get_state(first)
    _ = :sys.get_state(provider)
    refute_received {:test_google_stt_started, _, _}

    TestGoogleSTTTransport.deliver(
      first,
      ~s({"serverContent":{"inputTranscription":{"text":"first"}}})
    )

    assert %Event{kind: :turn_ended, turn_ref: ^turn, text: "first"} = next_event(session)
    second = replacement(monitor, first)
    assert :ok = Session.push_audio(session, <<2, 0>>)
    assert :ok = Session.push_audio(session, <<3, 0>>)
    assert :ok = Session.input_activity(session, :ended)
    refute_received {:test_google_stt_audio, _, _}
    TestGoogleSTTTransport.deliver(second, ~s({"setupComplete":{}}))
    assert_receive {:test_google_stt_audio, ^second, <<2, 0>>}
    assert_receive {:test_google_stt_audio, ^second, <<3, 0>>}
    assert_receive {:test_google_stt_control, ^second, payload}
    assert JSON.decode!(payload) == %{"realtimeInput" => %{"audioStreamEnd" => true}}

    send(
      provider,
      {:vxpipe_stt_transport, first, {:message, ~s({"voiceActivity":{"type":"ACTIVITY_START"}})}}
    )

    send(provider, {:expire, first})
    send(provider, {:renew, first})
    _ = :sys.get_state(provider)
    refute_received {:vxpipe_speech, %Event{}}
    refute_received {:test_google_stt_started, _, _}
    refute_received {:test_google_stt_audio, _, _}
    assert :ok = Session.push_audio(session, <<4, 0>>)
    assert_receive {:test_google_stt_audio, ^second, <<4, 0>>}
  end

  test "input sent before activity arrives gets a finalization window at renewal" do
    {session, first} = ready_session()
    monitor = Process.monitor(first)
    assert :ok = Session.push_audio(session, <<1, 0>>)
    assert_receive {:test_google_stt_audio, ^first, <<1, 0>>}
    TestGoogleSTTTransport.deliver(first, ~s({"goAway":{"timeLeft":"30s"}}))
    assert_receive {:test_google_stt_control, ^first, payload}, 1000
    assert JSON.decode!(payload) == %{"realtimeInput" => %{"audioStreamEnd" => true}}
    assert :ok = Session.push_audio(session, <<2, 0>>)
    TestGoogleSTTTransport.deliver(first, ~s({"voiceActivity":{"type":"ACTIVITY_START"}}))
    assert %Event{kind: :speech_started, turn_ref: turn} = next_event(session)
    send(Session.provider(session), {:settled, first})
    _ = :sys.get_state(Session.provider(session))
    assert :ok = Session.push_audio(session, <<3, 0>>)
    refute_received {:test_google_stt_audio, _, _}
    refute_received {:test_google_stt_started, _, _}

    TestGoogleSTTTransport.deliver(
      first,
      ~s({"serverContent":{"inputTranscription":{"text":"last"}}})
    )

    TestGoogleSTTTransport.deliver(first, ~s({"voiceActivity":{"type":"ACTIVITY_END"}}))
    assert %Event{kind: :turn_ended, turn_ref: ^turn, text: "last"} = next_event(session)
    second = replacement(monitor, first)
    TestGoogleSTTTransport.deliver(second, ~s({"setupComplete":{}}))
    assert_receive {:test_google_stt_audio, ^second, <<2, 0>>}
    assert_receive {:test_google_stt_audio, ^second, <<3, 0>>}
    refute_received {:test_google_stt_audio, _, _}
  end

  test "a second onset delayed past the previous final and end still owns the old audio" do
    {session, first} = ready_session()
    provider = Session.provider(session)
    monitor = Process.monitor(first)
    TestGoogleSTTTransport.deliver(first, ~s({"voiceActivity":{"type":"ACTIVITY_START"}}))
    assert %Event{kind: :speech_started, turn_ref: a} = next_event(session)
    send(provider, {:renew, first})

    TestGoogleSTTTransport.deliver(
      first,
      ~s({"serverContent":{"inputTranscription":{"text":"A"}}})
    )

    assert :ok = Session.input_activity(session, :ended)
    assert_receive {:test_google_stt_control, ^first, _}
    assert :ok = Session.push_audio(session, <<1, 0>>)
    assert_receive {:test_google_stt_audio, ^first, <<1, 0>>}
    TestGoogleSTTTransport.deliver(first, ~s({"voiceActivity":{"type":"ACTIVITY_END"}}))
    assert %Event{kind: :turn_ended, turn_ref: ^a, text: "A"} = next_event(session)
    assert_receive {:test_google_stt_control, ^first, _}, 1000
    TestGoogleSTTTransport.deliver(first, ~s({"voiceActivity":{"type":"ACTIVITY_START"}}))
    assert %Event{kind: :speech_started, turn_ref: b} = next_event(session)
    assert :ok = Session.push_audio(session, <<2, 0>>)
    send(provider, {:settled, first})
    _ = :sys.get_state(provider)
    refute_received {:test_google_stt_started, _, _}
    TestGoogleSTTTransport.deliver(first, ~s({"voiceActivity":{"type":"ACTIVITY_END"}}))

    TestGoogleSTTTransport.deliver(
      first,
      ~s({"serverContent":{"inputTranscription":{"text":"B"}}})
    )

    assert %Event{kind: :turn_ended, turn_ref: ^b, text: "B"} = next_event(session)
    second = replacement(monitor, first)
    TestGoogleSTTTransport.deliver(second, ~s({"setupComplete":{}}))
    assert_receive {:test_google_stt_audio, ^second, <<2, 0>>}
    refute_received {:test_google_stt_audio, _, _}
  end

  test "a buffered local end does not confirm the provider received the preceding audio" do
    {session, first} = ready_session()
    monitor = Process.monitor(first)
    send(Session.provider(session), {:renew, first})
    second = replacement(monitor, first)
    assert :ok = Session.push_audio(session, <<1, 0>>)
    assert :ok = Session.input_activity(session, :ended)
    TestGoogleSTTTransport.deliver(second, ~s({"setupComplete":{}}))
    assert_receive {:test_google_stt_audio, ^second, <<1, 0>>}
    assert_receive {:test_google_stt_control, ^second, _}
    TestGoogleSTTTransport.deliver(second, ~s({"goAway":{"timeLeft":"30s"}}))
    assert_receive {:test_google_stt_control, ^second, _}, 1000
    refute_received {:test_google_stt_started, _, _}
    assert :ok = Session.close(session)
  end

  test "a malformed setup acknowledgement cannot release queued PCM" do
    {session, first} = ready_session()
    monitor = Process.monitor(first)
    send(Session.provider(session), {:renew, first})
    second = replacement(monitor, first)
    assert :ok = Session.push_audio(session, <<1, 0>>)
    TestGoogleSTTTransport.deliver(second, ~s({"setupComplete":null}))
    assert_receive {:vxpipe_speech_closed, ^session, :session_failed}, 1000
    refute_received {:test_google_stt_audio, _, _}
  end

  test "a closing socket must actually terminate before a new one is started" do
    {session, first} = ready_session(hold_close: true)
    monitor = Process.monitor(first)
    send(Session.provider(session), {:renew, first})
    assert_receive {:test_google_stt_closing, ^first}
    _ = :sys.get_state(Session.provider(session))
    refute_received {:test_google_stt_started, _, _}
    assert :ok = Session.push_audio(session, <<2, 0>>)
    GenServer.stop(first)
    second = replacement(monitor, first)
    TestGoogleSTTTransport.deliver(second, ~s({"setupComplete":{}}))
    assert_receive {:test_google_stt_audio, ^second, <<2, 0>>}
  end

  test "a goAway with a failed successor retires the allocation without replay" do
    {session, first} = ready_session()
    monitor = Process.monitor(first)
    TestGoogleSTTTransport.deliver(first, ~s({"goAway":{"timeLeft":"30s"}}))
    second = replacement(monitor, first)
    assert :ok = Session.push_audio(session, <<2, 0>>)
    GenServer.stop(second, :simulated_connect_failure)
    assert_receive {:vxpipe_speech_closed, ^session, :session_failed}, 1000
    refute_received {:test_google_stt_audio, _, _}
    refute_received {:test_google_stt_started, _, _}
  end

  test "missing replacement acknowledgement fails within the setup deadline" do
    {session, first} = ready_session()
    monitor = Process.monitor(first)
    send(Session.provider(session), {:renew, first})
    second = replacement(monitor, first)
    send(Session.provider(session), {:setup_timeout, second})
    assert_receive {:vxpipe_speech_closed, ^session, :session_failed}, 1000
    refute_received {:test_google_stt_started, _, _}
  end

  test "replacement backlog is bounded to two seconds of 16 kHz audio" do
    {session, first} = ready_session()
    monitor = Process.monitor(first)
    send(Session.provider(session), {:renew, first})
    _ = replacement(monitor, first)
    for _ <- 1..2, do: assert(:ok = Session.push_audio(session, :binary.copy(<<0>>, 32_000)))
    assert {:error, _} = Session.push_audio(session, <<0, 0>>)
    assert_receive {:vxpipe_speech_closed, ^session, :session_failed}, 1000
    refute_received {:test_google_stt_audio, _, _}
  end

  defp ready_session(options \\ []) do
    {session, first} = start_session(options)
    assert_control(first, %{"setup" => %{"model" => "models/gemini-3.5-transcribe-live"}})
    TestGoogleSTTTransport.deliver(first, ~s({"setupComplete":{}}))
    assert %Event{kind: :ready} = next_event(session)
    {session, first}
  end

  defp replacement(monitor, first) do
    assert_receive {:DOWN, ^monitor, :process, ^first, :normal}, 1000
    assert_receive {:test_google_stt_started, second, _connection}, 1000
    assert_control(second, %{"setup" => %{"model" => "models/gemini-3.5-transcribe-live"}})
    second
  end

  describe "local VAD finalization" do
    test "a finalize request during speech flushes the utterance with audio stream end" do
      {session, wire} = start_session()
      assert_control(wire, %{"setup" => %{"model" => "models/gemini-3.5-transcribe-live"}})
      TestGoogleSTTTransport.deliver(wire, ~s({"setupComplete":{}}))
      assert %Event{kind: :ready} = next_event(session)
      assert {:ok, descriptor} = Session.describe(session)
      assert descriptor.turn_finalize?

      TestGoogleSTTTransport.deliver(wire, ~s({"voiceActivity":{"type":"ACTIVITY_START"}}))
      assert %Event{kind: :speech_started} = next_event(session)
      assert :ok = Session.input_activity(session, :ended)
      assert_receive {:test_google_stt_control, ^wire, control}
      assert JSON.decode!(control) == %{"realtimeInput" => %{"audioStreamEnd" => true}}
    end

    test "a finalize request without an active utterance sends nothing" do
      {session, wire} = start_session()
      assert_control(wire, %{"setup" => %{"model" => "models/gemini-3.5-transcribe-live"}})
      TestGoogleSTTTransport.deliver(wire, ~s({"setupComplete":{}}))
      assert %Event{kind: :ready} = next_event(session)
      assert :ok = Session.input_activity(session, :ended)
      refute_receive {:test_google_stt_control, ^wire, _control}, 100
    end
  end

  defp start_session(options \\ []) do
    tree = start_supervised!({CapabilityTree, owner: self()})
    assert {:ok, config} = STT.new(api_key: "synthetic-key")

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: STTSession,
               options: [
                 model: config.model,
                 encoding: config.encoding,
                 sample_rate: config.sample_rate
               ],
               private: [
                 config: config,
                 wire_module: TestGoogleSTTTransport,
                 wire_options: [observer: self()] ++ options
               ]
             )

    assert_receive {:test_google_stt_started, wire, _connection}, 1_000
    {session, wire}
  end

  defp assert_control(wire, %{"setup" => %{"model" => expected}}) do
    assert_receive {:test_google_stt_control, ^wire, payload}, 1_000
    assert %{"setup" => %{"model" => ^expected}} = JSON.decode!(payload)
  end

  defp next_event(session) do
    assert_receive {:vxpipe_speech, %Event{session: ^session} = event}, 1_000
    assert :ok = Session.ack(session, event)
    event
  end
end
