defmodule Vxpipe.Providers.Google.DuplexSessionTest do
  use ExUnit.Case, async: true
  @moduletag :capture_log
  alias Vxpipe.CallEngine.Speech.{CapabilityTree, Event, Session}
  alias Vxpipe.Providers.Google.{Duplex, DuplexSession}
  alias Vxpipe.CallEngine.TestGoogleSTSTransport, as: Wire
  @keepalive :binary.copy(<<0>>, 3_200)
  @tone :binary.copy(<<0, 16>>, 480)

  test "a live interaction acknowledges creation before continuous paced input and caller evidence" do
    {session, wire, context} = ready()
    pcm = :binary.copy(<<1, 0>>, 320)
    assert :ok = Session.push_audio(session, pcm, response_context: context)
    assert :ok = Session.push_audio(session, pcm, response_context: context)

    assert {:error, :unsupported_operation} =
             Session.push_text(session, "private", response_context: context)

    data = next_voice(wire, 50)
    assert Base.decode64!(data) == pcm
    assert %{"data" => ^data} = control(wire, "input.audio.append")
    assert %{"data" => silent} = control(wire, "input.audio.append")
    assert Base.decode64!(silent) == @keepalive
    transcript(wire, "user", "caller", "Hello")
    ref = event(session, :speech_started).turn_ref
    assert %Event{turn_ref: ^ref, text: "Hello", final: true} = event(session, :input_transcript)
    assert event(session, :turn_ended).turn_ref == ref
    output(wire, @tone)
    transcript(wire, "model", "agent", "Hi")
    assert %Event{turn_ref: reply, response_context: ^context} = event(session, :response_started)
    assert {:ok, _} = Session.admit_output(session, reply)
    assert_receive {:vxpipe_speech_audio, audio}, 1000
    :ok = Session.ack_audio(session, audio)
    output(wire, :binary.copy(<<0, 0>>, 19_200))
    assert event(session, :output_transcript).text == "Hi"
    assert :ok = Session.close(session)
    refute_received {:test_google_sts_started, _, _}
  end

  test "caller evidence can overlap a model burst without ending or relabeling it" do
    {session, wire, context} = ready()
    :ok = Session.push_audio(session, @tone, response_context: context)
    output(wire, @tone)
    start_transcript(wire, "model", "voice", "Hello")
    reply = event(session, :response_started).turn_ref
    assert {:ok, _} = Session.admit_output(session, reply)
    assert_receive {:vxpipe_speech_audio, audio}, 1000
    :ok = Session.ack_audio(session, audio)

    callers =
      for {word, frames} <- [{"Uh-huh", 1}, {"Tell me more about it", 50}] do
        start_transcript(wire, "user", word, word)

        for _ <- 1..frames do
          output(wire, @tone)
          assert_receive {:vxpipe_speech_audio, next}, 1000
          :ok = Session.ack_audio(session, next)
        end

        deliver(wire, "output.transcript.stop", %{"transcript_id" => word})
        caller = event(session, :speech_started).turn_ref
        assert caller != reply
        assert %Event{turn_ref: ^caller, text: ^word} = event(session, :input_transcript)
        assert event(session, :turn_ended).turn_ref == caller
        caller
      end

    assert length(Enum.uniq(callers)) == 2
    refute_received {:vxpipe_speech, %Event{kind: :interrupted}}
    deliver(wire, "output.transcript.stop", %{"transcript_id" => "voice"})
    output(wire, :binary.copy(<<0, 0>>, 19_200))
    assert %Event{turn_ref: ^reply, text: "Hello"} = event(session, :output_transcript)
    refute_received {:vxpipe_speech, %Event{kind: :response_started}}
  end

  test "a blocked audio sink exhausts bounded output credit and closes without replay" do
    {session, wire, context} = ready()
    pid = Session.provider(session)
    monitor = Process.monitor(pid)
    :ok = Session.push_audio(session, @tone, response_context: context)
    output(wire, @tone)
    reply = event(session, :response_started).turn_ref
    assert {:ok, _} = Session.admit_output(session, reply)
    assert_receive {:vxpipe_speech_audio, _}, 1000
    for _ <- 1..10, do: output(wire, :binary.copy(@tone, 10))
    _ = :sys.get_state(pid)
    refute_received {:vxpipe_speech_audio, _}
    output(wire, @tone)
    assert_receive {:DOWN, ^monitor, :process, ^pid, {:shutdown, :session_failed}}, 1000
    refute_received {:test_google_sts_started, _, _}
  end

  test "one tool call continues the audio clock until the result is returned exactly once" do
    {session, wire, context} = ready()
    :ok = Session.push_audio(session, <<0, 0>>, response_context: context)
    call = %{"call_id" => "id", "name" => "lookup", "arguments" => %{}}
    deliver(wire, "function_call", call)

    assert %Event{call_ref: ref, response_context: ^context, tool_name: "lookup"} =
             event(session, :tool_call)

    deliver(wire, "function_call", call)
    control(wire, "input.audio.append")

    assert :ok =
             Session.send_tool_result(session, ref, %{"found" => true}, response_context: context)

    assert %{"call_id" => "id", "result" => %{"found" => true}} = control(wire, "function_result")

    assert {:error, _} =
             Session.send_tool_result(session, ref, %{"found" => true}, response_context: context)

    refute_received {:vxpipe_speech, %Event{kind: :tool_call}}
  end

  test "a requested clean drain attaches once to the same interaction and accepts direct PCM" do
    {session, wire, context} = ready()
    :ok = Session.push_audio(session, <<0, 0>>, response_context: context)
    deliver(wire, "interaction.requires_reconnection", %{})
    Wire.peer_close(wire, :normal_or_no_status, "")
    assert_receive {:test_google_sts_started, next, _}, 1000
    assert next != wire
    assert %{"id" => "private-interaction"} = control(next, "interaction.connect")
    deliver(next, "interaction.connected", %{})
    output(next, @tone)
    assert event(session, :response_started).response_context == context
    refute_received {:vxpipe_speech, %Event{kind: :ready}}
    refute_received {:test_google_sts_started, _, _}
  end

  test "ambiguous loss cannot recreate the conversation" do
    {session, wire, _} = ready()
    pid = Session.provider(session)
    monitor = Process.monitor(pid)
    Wire.disconnect(wire)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _}, 1000
    refute_received {:test_google_sts_started, _, _}
  end

  for opening <- [:generated, {:fixed, "Welcome"}] do
    test "caller tracks queued before #{inspect(opening)} stay suppressed after authorization" do
      opening = unquote(Macro.escape(opening))
      {session, wire, context} = ready(opening)
      output(wire, @tone)
      transcript(wire, "model", "greeting", "Welcome")
      output(wire, :binary.copy(<<0, 0>>, 19_200))
      start_transcript(wire, "user", "early", "Private")
      assert :ok = Session.begin_opening(session, opening, response_context: context)
      assert %Event{response_context: ^context} = event(session, :response_started)
      deliver(wire, "output.transcript.stop", %{"transcript_id" => "early"})
      transcript(wire, "user", "fresh", "New")
      event(session, :speech_started)
      assert event(session, :input_transcript).text == "New"
    end
  end

  test "a fixed greeting sends only silence until verified" do
    {session, wire, context} = ready({:fixed, "Welcome"})
    assert :ok = Session.begin_opening(session, {:fixed, "Welcome"}, response_context: context)
    assert :ok = Session.push_audio(session, @tone, response_context: context)
    assert Base.decode64!(control(wire, "input.audio.append")["data"]) == @keepalive
    assert Base.decode64!(control(wire, "input.audio.append")["data"]) == @keepalive
  end

  test "a caller track on protected silence cannot interrupt the greeting or leak after it" do
    {session, wire, context} = ready({:fixed, "Welcome"})
    assert :ok = Session.begin_opening(session, {:fixed, "Welcome"}, response_context: context)
    start_transcript(wire, "user", "early", "Welcome")
    start_transcript(wire, "user", "late", "Private")
    start_transcript(wire, "model", "greeting", "Welcome")
    deliver(wire, "output.transcript.stop", %{"transcript_id" => "early"})
    output(wire, @tone)
    deliver(wire, "output.transcript.stop", %{"transcript_id" => "greeting"})
    output(wire, :binary.copy(<<0, 0>>, 19_200))
    assert %Event{response_context: ^context} = event(session, :response_started)
    deliver(wire, "output.transcript.stop", %{"transcript_id" => "late"})
    transcript(wire, "user", "fresh", "New")
    event(session, :speech_started)
    assert event(session, :input_transcript).text == "New"
    _ = :sys.get_state(Session.provider(session))
    refute_received {:vxpipe_speech, %Event{kind: :speech_started}}
  end

  test "a protected fixed opening buffers until its exact spoken words have been verified" do
    {session, wire, context} = ready({:fixed, "Welcome"})
    assert :ok = Session.begin_opening(session, {:fixed, "Welcome"}, response_context: context)
    assert Base.decode64!(control(wire, "input.audio.append")["data"]) == @keepalive
    output(wire, @tone)
    transcript(wire, "model", "first", "Welcome")
    refute_received {:vxpipe_speech_audio, _}
    output(wire, :binary.copy(<<0, 0>>, 19_200))
    assert %Event{turn_ref: reply, response_context: ^context} = event(session, :response_started)
    assert {:ok, _} = Session.admit_output(session, reply)
    assert_receive {:vxpipe_speech_audio, audio}, 1000
    assert String.starts_with?(audio.payload, @tone)
    :ok = Session.ack_audio(session, audio)
    assert event(session, :output_transcript).text == "Welcome"
  end

  @tag :integration
  test "normal scope teardown completes the interaction on the actual WebSocket" do
    peer =
      start_supervised!({Vxpipe.CallEngine.TestSpeechUpgradeServer, owner: self(), frames: []})

    assert_receive {:speech_upgrade_endpoint, url}
    tree = start_supervised!({CapabilityTree, owner: self()})
    {:ok, config} = Duplex.new(api_key: "test-key")

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: DuplexSession,
               options: [],
               private: [config: config, wire_module: __MODULE__, wire_options: [url: url]],
               owner: self()
             )

    assert_receive {:speech_upgrade_connected, ^peer}, 2000
    assert %{"event_type" => "interaction.create"} = GenServer.call(peer, :receive_client_json)

    :ok =
      GenServer.call(
        peer,
        {:send, [text: ~s({"event_type":"interaction.created","interaction_id":"session"})]}
      )

    event(session, :ready)
    assert :ok = Session.close(session)
    assert %{"event_type" => "interaction.complete"} = terminal_frame(peer, 50)
  end

  @tag :integration
  test "the capability recovers the last duration before a short call closes" do
    alias Vxpipe.CallEngine.Capability.SpeechToSpeech

    peer =
      start_supervised!({Vxpipe.CallEngine.TestSpeechUpgradeServer, owner: self(), frames: []})

    assert_receive {:speech_upgrade_endpoint, url}
    {:ok, config} = Duplex.new(api_key: "test-key")

    {:ok, private} =
      Vxpipe.CallEngine.Speech.PrivateInit.open(
        [config: config, wire_module: __MODULE__, wire_options: [url: url]],
        5000
      )

    sink = start_supervised!({Vxpipe.CallEngine.TestAudioOutputSink, observer: self()})

    tree =
      start_supervised!(
        {SpeechToSpeech.Tree,
         [
           owner: self(),
           agent_id: "agent1",
           human_id: "human1",
           provider: {DuplexSession, []},
           provider_private: private,
           sink: sink,
           frame_identity: %{},
           caller_source: :sts,
           room_format: Vxpipe.CallEngine.Media.RoomFormat.from_options([]),
           policy: %Vxpipe.CallEngine.MediaPolicy.Effective{
             audio_routes: :unrestricted,
             transcript_routes: :unrestricted,
             record_audio: true,
             save_transcripts: true
           },
           usage_context: %{
             tenant_id: "tenant",
             call_id: "call",
             room_id: "room",
             participant_id: "agent1"
           }
         ]}
      )

    capability = SpeechToSpeech.Tree.capability(tree)
    assert_receive {:speech_upgrade_connected, ^peer}, 2000
    assert %{"event_type" => "interaction.create"} = GenServer.call(peer, :receive_client_json)

    :ok =
      GenServer.call(
        peer,
        {:send, [text: ~s({"event_type":"interaction.created","interaction_id":"short"})]}
      )

    assert_receive {:vxpipe_sts_ready, ^capability}, 1000

    start_supervised!(
      {Task,
       fn ->
         assert %{"event_type" => "interaction.complete"} = terminal_frame(peer, 50)

         :ok =
           GenServer.call(
             peer,
             {:send,
              [
                text:
                  ~s({"event_type":"interaction.completed","usage":{"total_audio_seconds":1.25}})
              ]}
           )
       end}
    )

    assert [observation] = SpeechToSpeech.finish_usage(capability)
    assert observation.measurement.quantity == 1250
    assert [] == SpeechToSpeech.finish_usage(capability)
    refute_received {:vxpipe_usage_observations, _, _}
  end

  def start_link(opts) do
    url = opts[:transport_options][:url]

    Vxpipe.Providers.Google.DuplexSocket.start_link(
      Keyword.update!(opts, :connection, &%{&1 | url: url})
    )
  end

  defdelegate send_control(pid, json), to: Vxpipe.Providers.Google.DuplexSocket

  defp terminal_frame(peer, left) when left > 0 do
    case GenServer.call(peer, :receive_client_json) do
      %{"event_type" => "input.audio.append"} -> terminal_frame(peer, left - 1)
      frame -> frame
    end
  end

  test "duration reports are attributed to the actual voice provider" do
    {:ok, descriptor} = DuplexSession.configure([])
    context = %{tenant_id: "tenant", call_id: "call", room_id: "room", participant_id: "agent"}
    report = %{kind: :voice, milliseconds: 245}

    assert [observation] =
             Vxpipe.CallEngine.Capability.SpeechToSpeech.ProviderUsage.observations(
               context,
               descriptor,
               report
             )

    assert observation.provider.name == "google"
    assert observation.provider.model == "gemini-live-duplex-1"
  end

  test "only new duration is charged across a clean reattach" do
    {session, wire, _} = ready()

    status = fn w, s ->
      deliver(w, "interaction.status_update", %{
        "status" => "idle",
        "usage" => %{"total_audio_seconds" => s}
      })
    end

    status.(wire, 2)
    assert event(session, :provider_usage).usage == %{kind: :voice, milliseconds: 2000}
    deliver(wire, "interaction.requires_reconnection", %{})
    Wire.peer_close(wire, :normal_or_no_status, "")
    assert_receive {:test_google_sts_started, next, _}, 1000
    control(next, "interaction.connect")
    deliver(next, "interaction.connected", %{})
    for amount <- [2, 1, 2.25], do: status.(next, amount)
    assert event(session, :provider_usage).usage == %{kind: :voice, milliseconds: 250}
    refute_received {:vxpipe_speech, %Event{kind: :provider_usage}}
  end

  test "generated greeting can arrive before opening authorization" do
    {session, wire, context} = ready(:generated)
    output(wire, @tone)
    refute_received {:vxpipe_speech_audio, _}
    assert :ok = Session.begin_opening(session, :generated, response_context: context)
    assert event(session, :response_started).response_context == context
  end

  test "hold clears queued input and keeps the clock running on silence" do
    {session, wire, context} = ready()
    assert :ok = Session.set_input_hold(session, true)
    assert :ok = Session.push_audio(session, @tone, response_context: context)

    for _ <- 1..2 do
      assert Base.decode64!(control(wire, "input.audio.append")["data"]) ==
               @keepalive
    end

    transcript(wire, "user", "held", "Hello")
    _ = :sys.get_state(Session.provider(session))
    refute_received {:vxpipe_speech, %Event{kind: :input_transcript}}
  end

  test "a transcript spanning either hold boundary never becomes new caller input" do
    {session, wire, _} = ready()
    start_transcript(wire, "user", "before", "Old")
    assert :ok = Session.set_input_hold(session, true)
    _ = :sys.get_state(Session.provider(session))
    start_transcript(wire, "user", "during", "Private")
    assert :ok = Session.set_input_hold(session, false)
    _ = :sys.get_state(Session.provider(session))

    for id <- ["before", "during"],
        do: deliver(wire, "output.transcript.stop", %{"transcript_id" => id})

    transcript(wire, "user", "fresh", "New")
    event(session, :speech_started)
    assert event(session, :input_transcript).text == "New"
  end

  test "a complete sentence without word timings requires its whole burst to play" do
    {session, wire, context} = ready()
    :ok = Session.push_audio(session, <<0, 0>>, response_context: context)
    output(wire, :binary.copy(@tone, 50))
    first = event(session, :response_started).turn_ref
    assert {:ok, _} = Session.admit_output(session, first)
    transcript(wire, "model", "a", "A whole sentence")
    output(wire, :binary.copy(<<0, 0>>, 19_200))
    assert %Event{text: "A whole sentence", audio_end_ms: ms} = event(session, :output_transcript)
    assert ms >= 1000
  end

  test "a burst without a caller origin cannot donate words to the first admitted reply" do
    {session, wire, context} = ready()
    start_transcript(wire, "model", "a", "Old")
    output(wire, @tone)
    :ok = Session.push_audio(session, <<0, 0>>, response_context: context)
    output(wire, @tone)
    first = event(session, :response_started).turn_ref
    assert {:ok, _handle} = Session.admit_output(session, first)
    deliver(wire, "output.transcript.stop", %{"transcript_id" => "a"})
    transcript(wire, "model", "b", "New")
    output(wire, :binary.copy(<<0, 0>>, 19_200))
    assert %Event{text: "New"} = event(session, :output_transcript)
  end

  test "leading final text follows the first admitted burst even if one packet closes it" do
    {session, wire, context} = ready()
    :ok = Session.push_audio(session, <<0, 0>>, response_context: context)
    start_transcript(wire, "model", "a", "Clock")
    output(wire, @tone <> :binary.copy(<<0, 0>>, 19_200))
    first = event(session, :response_started).turn_ref
    assert {:ok, _handle} = Session.admit_output(session, first)
    assert %Event{text: "Clock", audio_end_ms: 820} = event(session, :output_transcript)
  end

  test "an empty fixed opening transcript cannot donate its buffered audio to a later greeting" do
    {session, wire, context} = ready({:fixed, "Welcome"})
    provider = Session.provider(session)
    monitor = Process.monitor(provider)
    assert :ok = Session.begin_opening(session, {:fixed, "Welcome"}, response_context: context)
    start_transcript(wire, "model", "a", "")
    output(wire, @tone <> :binary.copy(<<0, 0>>, 19_200))
    deliver(wire, "output.transcript.stop", %{"transcript_id" => "a"})
    assert_receive {:DOWN, ^monitor, :process, ^provider, _}, 500
    refute_received {:vxpipe_speech, %Event{kind: :response_started}}
  end

  for suffix <- ["", " extra"] do
    test "a fixed greeting waits for stop with suffix #{inspect(suffix)}" do
      fixed_late_stop(unquote(suffix))
    end
  end

  defp fixed_late_stop(suffix) do
    {session, wire, context} = ready({:fixed, "Welcome"})
    provider = Session.provider(session)
    monitor = Process.monitor(provider)
    assert :ok = Session.begin_opening(session, {:fixed, "Welcome"}, response_context: context)
    if suffix != "", do: output(wire, @tone)
    start_transcript(wire, "model", "a", "Welcome")
    output(wire, @tone <> :binary.copy(<<0, 0>>, 19_200))
    _ = :sys.get_state(provider)
    refute_received {:vxpipe_speech, %Event{kind: :response_started}}

    deliver(wire, "output.transcript.delta", %{
      "transcript_id" => "a",
      "transcription_type" => "final",
      "text" => suffix
    })

    deliver(wire, "output.transcript.stop", %{"transcript_id" => "a"})

    if suffix == "" do
      assert event(session, :response_started).response_context == context
    else
      assert_receive {:DOWN, ^monitor, :process, ^provider, _}, 1000
      refute_received {:vxpipe_speech, %Event{kind: :response_started}}
    end
  end

  test "final model deltas around the first audio belong to the burst even before stop" do
    {session, wire, context} = ready()
    :ok = Session.push_audio(session, <<0, 0>>, response_context: context)
    start_transcript(wire, "model", "a", "Clo")
    output(wire, @tone)
    first = event(session, :response_started).turn_ref
    assert {:ok, _handle} = Session.admit_output(session, first)

    for {kind, text} <- [{"interim", "private"}, {"final", "ck"}, {"final", " ready."}] do
      deliver(wire, "output.transcript.delta", %{
        "transcript_id" => "a",
        "transcription_type" => kind,
        "text" => text
      })
    end

    refute_received {:vxpipe_speech, %Event{kind: :output_transcript}}
    output(wire, :binary.copy(<<0, 0>>, 19_200))
    assert %Event{text: "Clock ready.", audio_end_ms: 820} = event(session, :output_transcript)
    deliver(wire, "output.transcript.stop", %{"transcript_id" => "a"})
    refute_received {:vxpipe_speech, %Event{kind: :output_transcript, text: "Clock ready."}}
  end

  test "a stop arriving after its burst closes cannot become the next reply" do
    {session, wire, context} = ready()
    :ok = Session.push_audio(session, <<0, 0>>, response_context: context)
    output(wire, @tone)
    first = event(session, :response_started).turn_ref
    assert {:ok, handle} = Session.admit_output(session, first)
    start_transcript(wire, "model", "a", "Old")
    output(wire, :binary.copy(<<0, 0>>, 19_200))
    assert %Event{text: "Old", audio_end_ms: 820} = event(session, :output_transcript)
    drain(session)
    assert :ok = Session.settle_output(session, handle, 820)
    output(wire, @tone)
    next = event(session, :response_started).turn_ref
    assert {:ok, _} = Session.admit_output(session, next)
    deliver(wire, "output.transcript.stop", %{"transcript_id" => "a"})
    transcript(wire, "model", "b", "New")
    output(wire, :binary.copy(<<0, 0>>, 19_200))
    assert event(session, :output_transcript).text == "New"
  end

  defp drain(session) do
    receive do
      {:vxpipe_speech_audio, audio} ->
        :ok = Session.ack_audio(session, audio)
        drain(session)

      {:vxpipe_speech, %Event{session: ^session, kind: :output_transcript, text: ""} = final} ->
        :ok = Session.ack(session, final)
        drain(session)

      {:vxpipe_speech, %Event{session: ^session, kind: :output_completed} = done} ->
        :ok = Session.ack(session, done)
    after
      1500 -> flunk("burst did not close")
    end
  end

  test "a failed audio write during clean drain waits for the matching close" do
    {session, wire, _} = ready()
    :ok = GenServer.call(wire, :drain_on_write)
    assert_receive {:test_google_sts_started, next, _}, 1000
    assert %{"id" => "private-interaction"} = control(next, "interaction.connect")
    assert :ok = Session.close(session)
  end

  test "a closing session takes the last confirmed duration without opening another leg" do
    {session, wire, _} = ready()
    :ok = GenServer.call(wire, :close_during_finish)

    assert %{kind: :voice, milliseconds: 3000} ==
             DuplexSession.finish_usage(Session.provider(session))

    assert :ok = Session.close(session)
    refute_received {:test_google_sts_started, _, _}
  end

  for boundary <- [:reject, :coalesced] do
    test "a #{boundary} boundary discards unresolved transcripts for the previous audio" do
      assert_isolated_reply(unquote(boundary))
    end
  end

  defp assert_isolated_reply(mode) do
    {session, wire, context} = ready()
    :ok = Session.push_audio(session, <<0, 0>>, response_context: context)
    start_transcript(wire, "model", "a", "Old")

    if mode == :reject,
      do: output(wire, @tone),
      else: output(wire, @tone <> :binary.copy(<<0, 0>>, 19_200) <> @tone)

    turn = event(session, :response_started).turn_ref
    assert :ok = Session.reject_response(session, turn)
    _ = :sys.get_state(Session.provider(session))
    if mode == :reject, do: output(wire, @tone)
    second = event(session, :response_started).turn_ref
    assert {:ok, _} = Session.admit_output(session, second)
    deliver(wire, "output.transcript.stop", %{"transcript_id" => "a"})
    transcript(wire, "model", "b", "New")
    output(wire, :binary.copy(<<0, 0>>, 19_200))
    assert event(session, :output_transcript).text == "New"
  end

  test "a rotation request does not authorize a reconnect after abnormal transport loss" do
    {session, wire, _} = ready()
    pid = Session.provider(session)
    monitor = Process.monitor(pid)
    deliver(wire, "interaction.requires_reconnection", %{})
    Wire.disconnect(wire)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _}, 1000
    refute_received {:test_google_sts_started, _, _}
  end

  defp ready(opening \\ nil) do
    tool = %{
      "name" => "lookup",
      "description" => "Look up",
      "parametersJsonSchema" => %{"type" => "object", "properties" => %{}}
    }

    {:ok, config} = Duplex.new(api_key: "test-key", opening: opening, tools: [tool])
    tree = start_supervised!({CapabilityTree, owner: self()})

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: DuplexSession,
               options: [],
               private: [config: config, wire_module: Wire, wire_options: [observer: self()]],
               owner: self()
             )

    assert_receive {:test_google_sts_started, wire, _}, 1000
    assert %{"model" => "gemini-live-duplex-1"} = control(wire, "interaction.create")
    refute_received {:vxpipe_speech, %Event{kind: :ready}}
    deliver(wire, "interaction.created", %{"interaction_id" => "private-interaction"})
    event(session, :ready)
    {session, wire, make_ref()}
  end

  defp next_voice(wire, left) when left > 0 do
    %{"data" => data} = control(wire, "input.audio.append")

    if Base.decode64!(data) == @keepalive,
      do: next_voice(wire, left - 1),
      else: data
  end

  defp control(wire, type), do: control(wire, type, 60)

  defp control(wire, type, remaining) when remaining > 0 do
    assert_receive {:test_google_sts_control, ^wire, encoded}, 1000

    case JSON.decode!(encoded) do
      %{"event_type" => ^type} = event -> event
      %{"event_type" => "input.audio.append"} -> control(wire, type, remaining - 1)
    end
  end

  defp deliver(wire, type, fields),
    do: Wire.deliver_sync(wire, JSON.encode!(Map.put(fields, "event_type", type)))

  defp output(wire, pcm),
    do: deliver(wire, "output.audio.append", %{"data" => Base.encode64(pcm)})

  defp transcript(wire, source, id, text) do
    start_transcript(wire, source, id, text)
    deliver(wire, "output.transcript.stop", %{"transcript_id" => id})
  end

  defp start_transcript(wire, source, id, text) do
    deliver(wire, "output.transcript.start", %{"transcript_id" => id, "source" => source})

    deliver(wire, "output.transcript.delta", %{
      "transcript_id" => id,
      "transcription_type" => "final",
      "text" => text
    })
  end

  defp event(session, kind) do
    assert_receive {:vxpipe_speech, %Event{session: ^session, kind: ^kind} = event}, 1000
    :ok = Session.ack(session, event)
    event
  end
end
