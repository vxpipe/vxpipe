defmodule Vxpipe.CallEngine.Speech.RecognitionTerminationTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine
  alias Vxpipe.CallEngine.Archive.Fact
  alias Vxpipe.CallEngine.Capability.SpeechToText
  alias Vxpipe.CallEngine.CapabilityCatalog
  alias Vxpipe.CallEngine.Command.AttachConnection
  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.Media.Ingress
  alias Vxpipe.CallEngine.{CallInvocation, Flow, FlowCompiler, RoomAuthority, TestCallStartup}

  alias Vxpipe.CallEngine.{
    TestCollectingArchiveWriter,
    TestTenantCredentialSource,
    TestTransferConnection
  }

  alias Vxpipe.CallEngine.Speech.NativeWire
  alias Vxpipe.CallEngine.TestCartesiaSTTTransport
  alias Vxpipe.CallEngine.TestElevenLabsScribeTransport
  alias Vxpipe.CallEngine.TestGoogleSTTTransport
  alias Vxpipe.CallEngine.TestSpeechToTextTransport

  @external_resource Path.expand("../../../fixtures/speech/installed.json", __DIR__)
  @track %{track_id: "mic", codec: :linear16, sample_rate: 16_000, channels: 1}

  alias Vxpipe.CallEngine.TestPlayedSpeechRoom, as: PlayedRoom
  alias Vxpipe.CallEngine.Event.TextOutput

  @tag :played_speech
  test "cancelling while finish is paused records accepted audio under the original job once" do
    ctx = PlayedRoom.room()
    PlayedRoom.speak(ctx)
    assert_receive {:allocated, provider, _}, 1_000
    assert_receive {:clip_command, ^provider, {:audio, _}, accept}, 1_000
    GenServer.reply(accept, :ok)
    assert_receive {:clip_command, ^provider, :finish, _}, 1_000
    assert :ok = CallEngine.Capability.SpeechToSpeech.hold(ctx.capability)

    assert_receive {:test_archive_fact,
                    %{
                      kind: :usage_observed,
                      payload: %{
                        "capability" => "speech_to_text",
                        "measurement" => %{"unit" => "samples", "quantity" => 320}
                      }
                    } = samples},
                   1_000

    assert_receive {:test_archive_fact,
                    %{
                      kind: :usage_observed,
                      payload: %{"capability" => "speech_to_text", "outcome" => "cancelled"}
                    } = terminal},
                   1_000

    assert samples.payload["attempt_id"] == terminal.payload["attempt_id"]

    refute_received {:test_archive_fact,
                     %{
                       kind: :usage_observed,
                       payload: %{
                         "capability" => "speech_to_text",
                         "measurement" => %{"unit" => "samples"}
                       }
                     }}

    refute_received {:vxpipe_event, %TextOutput{}}
  end

  for row <- @external_resource |> File.read!() |> JSON.decode!(),
      row["capability"] == "stt",
      stop <- [:detach, :hangup] do
    @tag recognizer: row["model"]
    test "#{row["provider"]} #{row["model"]} ends the same attempt once on #{stop} before audio" do
      verify_attempt(unquote(Macro.escape(row)), unquote(stop))
    end
  end

  defp verify_attempt(row, stop) do
    plan = compile_plan(row)
    assert {:ok, room} = TestCallStartup.start_call(plan, startup(plan, row))

    sink = start_supervised!({CallEngine.TestAudioOutputSink, observer: self()})

    assert {:ok, attachment} =
             TestCallStartup.attach_caller(plan, room, sink,
               connection_id: "mic",
               input_track: @track
             )

    request = acknowledge(row["provider"])
    TestCallStartup.await_ready(plan.room_id, sink)
    capability = ready_recognizer(attachment)
    monitor = Process.monitor(capability)
    assert [{owner, _}] = Registry.lookup(CallEngine.RoomRegistry, {plan.tenant_id, plan.room_id})
    room_monitor = Process.monitor(owner)

    records = end_attempt(stop, plan, room, owner)
    assert_receive {:DOWN, ^monitor, :process, ^capability, _}, 2_000
    assert_receive {:DOWN, ^room_monitor, :process, ^owner, {:shutdown, :api_hangup}}, 2_000

    assert [first, last] = records
    assert first["outcome"] == "in_progress"
    assert last["outcome"] == "cancelled"
    assert is_nil(first["measurement"]) and is_nil(last["measurement"])
    assert is_binary(first["attempt_id"]) and last["attempt_id"] == first["attempt_id"]
    interval = first["attribution"]["service_interval_id"]
    assert is_binary(interval) and last["attribution"]["service_interval_id"] == interval
    selection = Map.fetch!(plan.participants, plan.entry_caller).capabilities.speech_to_text
    integration = CapabilitySelection.identity(selection, plan.tenant_id)

    for record <- [first, last] do
      assert record["provider"]["name"] == row["usage"]["provider"]
      assert record["provider"]["model"] == row["usage"]["model"]
      assert record["provider"]["integration_id"] == integration
      assert record["provider"]["request_id"] == request
    end
  end

  defp compile_plan(row) do
    human = %{
      type: "human",
      connection: %{service: "web", mode: "receive", admission: "start_call"}
    }

    assistant = %{
      type: "agent",
      prompt: "Wait for the caller.",
      first_message: %{mode: "wait_for_input"},
      tools: %{},
      transfers: []
    }

    capabilities = %{
      speech_to_text: Map.take(row, ~w(provider model options)),
      llm: %{provider: "fixture", model: "default"},
      text_to_speech: %{provider: "morse_code", model: "morse"}
    }

    assert {:ok, spec} =
             Flow.new(
               %{
                 schema_version: Flow.schema_version(),
                 incoming_call: %{caller: "caller", handled_by: "receiver"},
                 defaults: %{model_type: "llm", capabilities: capabilities},
                 media_policy: %{save_transcripts: true},
                 call_variables: %{sections: %{}},
                 participants: %{"caller" => human, "receiver" => assistant},
                 limits: %{max_duration_ms: 60_000}
               },
               resource_id: "recognition",
               revision: 1
             )

    assert {:ok, invocation} =
             CallInvocation.new(
               %{flow: %{id: "recognition", revision: 1}, transport: %{type: "web"}},
               tenant_id: "recognition-tenant",
               actor_id: "operator"
             )

    assert {:ok, plan} = FlowCompiler.compile(spec, invocation, %{host_tools: %{}})
    plan
  end

  defp startup(plan, row) do
    provider = row["provider"]
    selection = Map.fetch!(plan.participants, plan.entry_caller).capabilities.speech_to_text
    assert {:ok, adapter} = CapabilityCatalog.adapter(selection)

    bindings =
      if provider == "morse_code",
        do: %{},
        else: %{{plan.tenant_id, provider, "default"} => payload(provider)}

    settings = wire_options(provider)

    [
      credential_source: {TestTenantCredentialSource, {self(), bindings}},
      speech_runtime: [speech_to_text: [providers: %{adapter => settings}]],
      archive: [
        enabled: true,
        writer: {TestCollectingArchiveWriter, self()},
        maximum_pending_facts: 64,
        retry_delay_ms: 5,
        drain_timeout_ms: 1_000
      ]
    ]
  end

  defp payload("morse_code_api"), do: %{"base_url" => "https://morsecode.vxpipe.com"}
  defp payload("soniox"), do: %{"api_key" => "offline", "region" => "us"}
  defp payload(_), do: %{"api_key" => "offline"}

  defp wire_options("morse_code"), do: []

  defp wire_options(provider),
    do: [
      enabled: true,
      wire_module: transport(provider),
      wire_options: [observer: self(), ready_on_start: true]
    ]

  defp transport("deepgram"), do: TestSpeechToTextTransport
  defp transport("google"), do: TestGoogleSTTTransport
  defp transport(provider) when provider in ~w(assemblyai cartesia), do: TestCartesiaSTTTransport

  defp transport(provider) when provider in ~w(elevenlabs morse_code_api),
    do: TestElevenLabsScribeTransport

  defp transport(provider) when provider in ~w(fish_audio inworld mistral sarvam soniox),
    do: NativeWire

  defp acknowledge("morse_code"), do: nil

  defp acknowledge(provider) when provider in ~w(elevenlabs morse_code_api) do
    assert_receive {:scribe_started, wire}, 2_000
    assert :ok = TestElevenLabsScribeTransport.deliver(wire, {:ready, "session-ready"})
    "session-ready"
  end

  defp acknowledge(provider) when provider in ~w(assemblyai cartesia) do
    assert_receive {:cartesia_stt_started, wire, _}, 2_000

    frame =
      if provider == "assemblyai",
        do: %{type: "Begin", id: "stream-ready"},
        else: %{type: "connected", request_id: "stream-ready"}

    assert :ok = TestCartesiaSTTTransport.deliver(wire, frame)
    "stream-ready"
  end

  defp acknowledge("google") do
    assert_receive {:test_google_stt_started, _, _}, 2_000
    nil
  end

  defp acknowledge("deepgram") do
    assert_receive {:test_stt_transport_started, _, _}, 2_000
    "fixture-ready"
  end

  defp acknowledge("fish_audio") do
    assert_receive {:native_connected, wire, owner, _}, 2_000
    assert_receive {:native_sent, ^wire, :configure}, 2_000
    frame = %{"type" => "session_started", "request_id" => "fish-request"}
    send(owner, {:vxpipe_stt_transport, wire, {:message, frame}})
    "fish-request"
  end

  defp acknowledge("sarvam") do
    assert_receive {:native_connected, wire, owner, _}, 2_000
    send(owner, {:vxpipe_stt_transport, wire, {:message, ~s({"event":"session.begin"})}})
    nil
  end

  defp acknowledge("mistral") do
    assert_receive {:native_connected, wire, owner, _}, 2_000

    send(
      owner,
      {:vxpipe_stt_transport, wire, {:message, ~s({"type":"session.created","session":{}})}}
    )

    assert_receive {:native_sent, ^wire, {:configure, settings}}, 2_000
    response = JSON.encode!(%{type: "session.updated", session: settings})
    send(owner, {:vxpipe_stt_transport, wire, {:message, response}})
    nil
  end

  defp acknowledge(provider) when provider in ~w(inworld soniox) do
    assert_receive {:native_connected, wire, _, _}, 2_000
    assert_receive {:native_sent, ^wire, {:configure, _}}, 2_000
    nil
  end

  defp ready_recognizer(attachment) do
    assert {:ok, resources} = Ingress.readiness_resources(attachment.media_ingress)
    speech = Enum.find(resources, &(&1.kind == :speech_to_text))
    assert {:ok, _, :ready} = SpeechToText.readiness(speech.instance)
    speech.instance
  end

  defp end_attempt(:hangup, plan, room, _owner) do
    assert :ok = CallEngine.hangup_call(plan.tenant_id, plan.room_id, room.incarnation_id)
    observations(:archive_stream_closed, room.incarnation_id, [])
  end

  defp end_attempt(:detach, plan, room, owner) do
    assert {:ok, command} =
             AttachConnection.new(
               tenant_id: plan.tenant_id,
               actor_id: plan.actor_id,
               room_id: plan.room_id,
               incarnation_id: room.incarnation_id,
               participant_id: Map.fetch!(plan.participants, plan.entry_caller).participant_id,
               connection_id: "mic",
               deadline: DateTime.add(DateTime.utc_now(), 5, :second)
             )

    assert :ok =
             TestTransferConnection.run(command, fn ->
               RoomAuthority.detach_connection(owner, command, self())
             end)

    records = observations(:connection_detached, room.incarnation_id, [])
    assert [] = end_attempt(:hangup, plan, room, owner)
    records
  end

  defp observations(boundary, incarnation, acc) do
    receive do
      {:test_archive_fact, %Fact{incarnation_id: ^incarnation, kind: ^boundary}} ->
        Enum.reverse(acc)

      {:test_archive_fact,
       %Fact{
         incarnation_id: ^incarnation,
         kind: :usage_observed,
         payload: %{"capability" => "speech_to_text"} = record
       }} ->
        observations(boundary, incarnation, [record | acc])
    after
      2_000 -> flunk("missing archive boundary #{boundary}")
    end
  end
end
