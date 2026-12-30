defmodule Vxpipe.CallEngine.RoomAuthority.STSTransferRoomTest do
  use ExUnit.Case, async: false

  alias Vxpipe.CallEngine
  alias Vxpipe.CallEngine.{CallInvocation, Flow, FlowCompiler, RoomAuthority}
  alias Vxpipe.CallEngine.Command.AttachConnection
  alias Vxpipe.CallEngine.ParticipantCapabilitySupervisor
  alias Vxpipe.CallEngine.Speech.Session
  alias Vxpipe.CallEngine.TestAudioOutputSink
  alias Vxpipe.CallEngine.TestCallStartup
  alias Vxpipe.CallEngine.TestFishLiveWire, as: Wire
  alias Vxpipe.CallEngine.TestGPTLiveTransport
  alias Vxpipe.CallEngine.TestTenantCredentialSource
  alias Vxpipe.CallEngine.TestTransferConnection
  alias Vxpipe.CallEngine.Tool.Context, as: ToolContext
  alias Vxpipe.CallEngine.Tool.ParticipantTransfer.Request
  import Vxpipe.CallEngine.TestMorseTransferRoom, only: [morse_room: 1, morse_room: 2]
  alias Vxpipe.Providers.OpenAI.GPTLiveSession

  @tenant "tenant-sts-transfer"

  setup do
    original = Application.fetch_env!(:vxpipe_call_engine, CallEngine.Application)

    agent_runtime =
      original
      |> Keyword.fetch!(:agent_runtime)
      |> Keyword.put(
        :fixture,
        {CallEngine.TestSelectiveAgentRuntimeModelProvider, [owner: self()]}
      )

    Application.put_env(
      :vxpipe_call_engine,
      CallEngine.Application,
      Keyword.put(original, :agent_runtime, agent_runtime)
    )

    on_exit(fn -> Application.put_env(:vxpipe_call_engine, CallEngine.Application, original) end)
    :ok
  end

  test "a caller press transfers an active Morse agent and retires its session" do
    context = room("test:scripted")
    monitor = Process.monitor(context.capability)

    assert {:ok, :started} =
             CallEngine.keypad_input(
               @tenant,
               context.plan.room_id,
               context.opened.incarnation_id,
               context.caller.participant_id,
               "6",
               %{source: :media_stream, event_id: "sts:1"}
             )

    assert_receive {:DOWN, ^monitor, :process, _, _}, 5_000

    assert :sys.get_state(context.authority).text_capability.participant_id ==
             context.destination.participant_id
  end

  @tag :coordinator_handoff
  test "retirement tolerates a replacement speech actor whose input is not ready yet" do
    ctx = room("test:scripted")
    # Capture the state between replacement and its asynchronous ready notice.
    state =
      :sys.replace_state(ctx.authority, fn state ->
        connection = Map.fetch!(state.connections, ctx.command.connection_id)

        state
        |> RoomAuthority.SpeechToSpeech.stop()
        |> RoomAuthority.SpeechToSpeech.maybe_start(connection)
      end)

    refute Map.has_key?(state.speech_to_speech_capability, :ingress)

    {agent, activation, source} = RoomAuthority.active_participant(state)
    owner = Map.fetch!(state.participant_supervisors, agent.participant_id)

    request = %{
      source_participant_id: agent.participant_id,
      source_activation_id: activation,
      source_capability: source,
      tool_call_id: nil
    }

    entry = %{participant_id: agent.participant_id, participant_supervisor: owner}

    retained =
      RoomAuthority.ParticipantTransfer.RetiringSpeechSource.retain(
        %{state | pending_agent_teardowns: %{source => entry}},
        request,
        :detach
      )

    assert is_nil(retained.speech_to_speech_capability)
    assert is_nil(retained.speech_to_speech_runtime)
    assert Map.has_key?(retained.pending_agent_teardowns, source)
  end

  test "a transferred speech-to-speech agent hears and answers the original caller" do
    context = room(%{speech_to_speech: %{provider: "morse_code", model: "morse-duplex"}})
    destination = context.destination.participant_id
    source = context.capability
    monitor = Process.monitor(source)
    bridge = CallEngine.Capability.SpeechToSpeech.Tree.tool_completions(source)
    :ok = :sys.suspend(bridge)

    owner =
      try do
        assert :ok =
                 CallEngine.Capability.SpeechToSpeech.push_text(
                   source,
                   ~s(TOOL transfer {"destination":"billing"})
                 )

        assert_receive {:vxpipe_event, %CallEngine.Event.ToolCallCompleted{name: "transfer"}},
                       5_000

        state = :sys.get_state(context.authority)
        retiring = Map.fetch!(state.pending_agent_teardowns, source)
        assert retiring.completion_bridge == bridge
        CallEngine.SpeechOwnership.assert_sts(retiring.participant_supervisor, source)

        CallEngine.SpeechOwnership.assert_sts(
          Map.fetch!(state.participant_supervisors, destination),
          state.speech_to_speech_capability.pid
        )

        Process.monitor(GenServer.whereis(retiring.participant_supervisor))
      after
        :sys.resume(bridge)
      end

    assert_receive {:DOWN, ^monitor, :process, ^source, _reason}, 5_000
    assert_receive {:DOWN, ^owner, :process, _, _}, 5_000

    speak_to_destination(context, destination)
    caller = context.caller.participant_id

    assert_receive {:vxpipe_event,
                    %Vxpipe.CallEngine.Event.ParticipantTranscription{
                      participant_id: ^caller,
                      text: "HI",
                      final: true
                    }},
                   5_000

    assert_receive {:vxpipe_event,
                    %Vxpipe.CallEngine.Event.AgentSpeechStarted{participant_id: ^destination}},
                   5_000

    assert_receive {:test_audio_output, _,
                    %{audio_scope: :conversation, output_generation: generation}},
                   2_000

    assert generation > 0
  end

  test "Live 3 activates the destination language model only after committing its speech input" do
    {context, task, wire} = transfer_to_live()
    assert :sys.get_state(context.authority).speech_to_speech_capability.pid == context.capability
    refute_received {:test_agent_runtime_stream, _, _}

    Wire.ready(wire)

    assert {:ok, %{"destination" => "billing"}} = Task.await(task, 5000)
    state = :sys.get_state(context.authority)
    assert state.text_capability.participant_id == context.destination.participant_id
    assert state.speech_to_speech_capability.participant_id == context.destination.participant_id
    assert is_nil(state.text_to_speech_capability)

    Wire.deliver(wire, %{"type" => "turn.speech_started", "turn_id" => "one"})

    Wire.deliver(wire, %{
      "type" => "turn.committed",
      "turn_id" => "one",
      "kind" => "turn",
      "text" => "Billing please"
    })

    assert_receive {:test_agent_runtime_stream, model, request}, 2000
    assert List.last(request.messages).content =~ "Billing please"

    text =
      JSON.encode!(%{
        type: "participant_message",
        participant_id: "billing",
        agent_mode: "speaker",
        message: "Ready."
      })

    {:ok, reply} = Vxpipe.AgentRuntime.ModelResponse.new(text: text, tool_calls: [])
    send(model, {:test_agent_runtime_response, {:ok, reply}})
    assert_receive {:live_sent, ^wire, %{"type" => "reply.text", "text" => "Ready."}}, 2000
    refute_received {:test_agent_runtime_stream, _, _}
  end

  test "failed Live 3 preparation retires both candidate owners and resumes the source" do
    {context, task, wire} = transfer_to_live()

    capability =
      ParticipantCapabilitySupervisor.whereis_speech_to_speech(
        context.plan.tenant_id,
        context.plan.room_id,
        context.destination.participant_id
      )

    assert is_pid(capability)
    speech = Process.monitor(capability)
    socket = Process.monitor(wire)
    id = context.destination.activation_id
    coordinator = CallEngine.AgentActivationSupervisor.whereis_child(id, :coordinator)
    assert is_pid(coordinator)
    llm = Process.monitor(coordinator)
    Wire.deliver(wire, %{"type" => "error", "code" => "invalid_voice"})
    assert {:error, :unavailable} = Task.await(task, 5000)
    assert_receive {:DOWN, ^speech, :process, ^capability, _}, 2000
    assert_receive {:DOWN, ^socket, :process, ^wire, _}, 2000
    assert_receive {:DOWN, ^llm, :process, ^coordinator, _}, 2000
    refute_received {:test_agent_runtime_stream, _, _}
    assert_source_resumed(context)
    assert_receive {:test_audio_output, _, %{audio_scope: :conversation}}, 2000
  end

  for recipient <- [:speech, :text, :interrupted] do
    @tag :coordinator_handoff
    test "a Live 3 coordinator hands off the caller across #{recipient} transfer" do
      verify_coordinator_handoff(unquote(recipient))
    end
  end

  defp verify_coordinator_handoff(recipient) do
    models =
      case recipient do
        :speech ->
          %{speech_to_speech: %{provider: "morse_code", model: "morse-duplex"}}

        kind when kind in [:text, :interrupted] ->
          %{
            llm: %{provider: "fixture", model: "test:scripted"},
            text_to_speech: %{provider: "morse_code", model: "morse"}
          }
      end

    {ctx, task, wire} =
      transfer_to_live(
        onward?: true,
        onward_models: models,
        caller_stt?: true,
        transcript_policy: :selected,
        privacy_participant?: true,
        media_policy: %{record_audio: true}
      )

    Wire.ready(wire)
    assert {:ok, %{"destination" => "billing"}} = Task.await(task, 5_000)
    complete_agent_transfer(ctx)

    state = :sys.get_state(ctx.authority)
    {agent, activation, coordinator} = RoomAuthority.active_participant(state)
    assert agent.participant_id == ctx.destination.participant_id
    actor = state.speech_to_speech_capability.pid
    refute actor == coordinator
    monitor = Process.monitor(actor)

    if recipient == :interrupted do
      # Preserve the coordinator and runtime across loss of its speech binding.
      stopped = :sys.replace_state(ctx.authority, &RoomAuthority.SpeechToSpeech.stop/1)
      assert is_nil(stopped.speech_to_speech_capability)
      assert stopped.speech_to_speech_runtime.participant_id == agent.participant_id
    end

    destination = Map.fetch!(ctx.plan.participants, "support")

    next =
      %{
        ctx
        | agent: %{agent | activation_id: activation},
          capability: coordinator,
          destination: destination
      }
      |> Map.merge(%{from_key: "billing", to_key: "support"})

    assert {:ok, %{"destination" => "support"}} = Task.await(transfer(next), 5_000)
    complete_agent_transfer(next)
    assert_receive {:DOWN, ^monitor, :process, ^actor, _}, 5_000
    current = :sys.get_state(ctx.authority)
    policy = CallEngine.MediaPolicy.Authority.snapshot(current.media_policy_authority)
    assert MapSet.member?(policy.present_participant_ids, destination.participant_id)
    refute Map.has_key?(current.pending_agent_teardowns, coordinator)

    assert {:ok, updated} =
             CallEngine.MediaPolicy.Authority.admit(
               current.media_policy_authority,
               ctx.plan.participants["privacy"].participant_id
             )

    assert updated.revision > policy.revision
    refute updated.effective.record_audio

    if recipient == :speech do
      id = destination.participant_id
      speak_to_destination(ctx, id)

      assert_receive {:vxpipe_event, %CallEngine.Event.AgentSpeechStarted{participant_id: ^id}},
                     5_000
    else
      assert is_nil(current.speech_to_speech_runtime)
      send_caller_word(ctx, nil)
      assert_receive {:test_agent_runtime_stream, _, request}, 2000
      assert List.last(request.messages).content =~ "HI"
    end
  end

  defp transfer_to_live(options \\ []) do
    bindings = %{{@tenant, "fish_audio", "default"} => %{"api_key" => "test-only"}}

    context =
      morse_room(
        %{
          speech_to_speech: %{provider: "fish_audio", model: "live-3"},
          llm: %{provider: "fixture", model: "test:scripted"}
        },
        [credential_source: {TestTenantCredentialSource, {:await, self(), bindings}}] ++ options
      )

    task = transfer(context)

    TestCallStartup.install_sts_fixture(context.authority,
      wire_module: Wire,
      wire_options: [observer: self()]
    )

    assert_receive {:live_wire, wire}, 2000
    assert_receive {:live_sent, ^wire, %{"type" => "session.start"}}, 2000
    {context, task, wire}
  end

  test "a fixed destination opening waits for caller input to be armed" do
    context =
      morse_room(%{speech_to_speech: %{provider: "morse_code", model: "morse-duplex"}},
        source_control?: true,
        first_message: %{mode: "fixed", text: "HELLO"}
      )

    task = transfer(context)
    assert_receive {:test_sts_source_hold, connection, hold}, 5_000

    receipt = %{
      attachment: hold.attachment,
      token: hold.token,
      receiver: self(),
      old_epoch: make_ref(),
      held_epoch: make_ref()
    }

    assert :ok = TestTransferConnection.complete_source_hold(connection, {:ok, receipt})
    assert_receive {:test_sts_source_arm, ^connection, arm}, 5_000
    refute_received {:vxpipe_event, %Vxpipe.CallEngine.Event.ToolCallCompleted{name: "transfer"}}
    assert :ok = TestTransferConnection.complete_source_arm(connection, {:ok, arm.active_epoch})
    assert {:ok, %{"destination" => "billing"}} = Task.await(task, 5_000)

    assert_receive {:test_audio_output, _,
                    %{audio_scope: :conversation, output_generation: generation}},
                   2_000

    assert generation > 0
  end

  test "a transfer keeps the source when destination policy forbids the caller microphone" do
    context =
      morse_room(%{speech_to_speech: %{provider: "morse_code", model: "morse-duplex"}},
        destination_policy: %{audio_routes: %{"billing" => ["caller"]}}
      )

    assert {:error, :unavailable} = Task.await(transfer(context), 5_000)
    attachment = TestTransferConnection.attachment(context.command)

    assert {:ok, %{ingress: ingress}} =
             CallEngine.speech_to_speech_input_configuration(attachment)

    assert ingress == :sys.get_state(context.capability).input
  end

  test "a speech destination that fails during preparation leaves the caller with the source" do
    context = room(%{speech_to_speech: %{provider: "morse_code", model: "morse-duplex"}})
    connection = TestTransferConnection.run(context.command, &self/0)
    assert :ok = GenServer.call(connection, :defer_readiness)
    task = transfer(context)
    assert_receive {:test_transfer_readiness_waiting, ^connection}, 5_000

    destination =
      ParticipantCapabilitySupervisor.whereis_speech_to_speech(
        context.plan.tenant_id,
        context.plan.room_id,
        context.destination.participant_id
      )

    assert is_pid(destination)
    monitor = Process.monitor(destination)
    send(context.authority, {:vxpipe_sts_unavailable, destination, :session_failed})
    assert_receive {:DOWN, ^monitor, :process, ^destination, _reason}, 5_000
    assert :ok = GenServer.call(connection, :complete_readiness)
    assert {:error, :unavailable} = Task.await(task, 5_000)
    assert_source_resumed(context)

    assert_receive {:test_audio_output, _,
                    %{audio_scope: :conversation, output_generation: generation}},
                   2_000

    assert generation > 0
  end

  for timing <- [:before, :during], controlled? <- [false, true] do
    @tag :gap_handoff
    test "a reporting gap #{timing} preparation permits a direct transfer, controlled = #{controlled?}" do
      reporting_transfer(unquote(timing), unquote(controlled?))
    end
  end

  @tag :gap_handoff
  test "a retired reporter does not block the earlier agent when a transfer fails" do
    context =
      morse_room(
        %{speech_to_speech: %{provider: "morse_code", model: "morse-duplex"}},
        transcript_policy: :selected,
        caller_stt?: true,
        media_policy: %{save_transcripts: true}
      )

    connection = :sys.get_state(context.authority).connections[context.command.connection_id]
    speech = connection.speech_to_text
    close_reporter(speech.capability, :sys.get_state(speech.capability).session)
    peer = connection.pid
    :ok = GenServer.call(peer, :defer_readiness)
    task = transfer(context)
    assert_receive {:test_transfer_readiness_waiting, ^peer}, 3_000

    destination =
      ParticipantCapabilitySupervisor.whereis_speech_to_speech(
        context.plan.tenant_id,
        context.plan.room_id,
        context.destination.participant_id
      )

    monitor = Process.monitor(destination)
    send(context.authority, {:vxpipe_sts_unavailable, destination, :session_failed})
    assert_receive {:DOWN, ^monitor, :process, ^destination, _}, 2_000
    :ok = GenServer.call(peer, :complete_readiness)
    assert {:error, :unavailable} = Task.await(task, 5_000)
    assert_source_resumed(context)
    assert_receive {:test_audio_output, _, %{audio_scope: :conversation}}, 2_000
  end

  defp reporting_transfer(timing, controlled?) do
    context =
      morse_room(
        %{speech_to_speech: %{provider: "morse_code", model: "morse-duplex"}},
        transcript_policy: :selected,
        caller_stt?: true,
        source_control?: controlled?,
        media_policy: %{save_transcripts: true}
      )

    connection = :sys.get_state(context.authority).connections[context.command.connection_id]
    peer = connection.pid
    speech = connection.speech_to_text
    binding = :sys.get_state(speech.capability)
    assert binding.reporting_only?
    assert is_integer(binding.policy_revision)
    assert :sys.get_state(speech.ingress).native_generation == binding.session.generation

    assert CallEngine.MediaPolicy.Snapshot.interval(
             :sys.get_state(speech.ingress).policy,
             :speech_to_text,
             context.caller.participant_id
           ) == binding.policy_revision

    if timing == :before, do: close_reporter(speech.capability, binding.session)
    :ok = GenServer.call(peer, :defer_readiness)
    task = transfer(context)

    assert_receive {:vxpipe_transfer_progress, attempt,
                    %{phase: :preparing, destination: "billing"}},
                   1_000

    if controlled? do
      assert_receive {:test_sts_source_hold, ^peer, hold}, 1_000
      refute_receive {:test_transfer_readiness_waiting, ^peer}, 300
      if timing == :during, do: close_reporter(speech.capability, binding.session)
      acknowledge_hold(peer, hold)
    end

    assert_receive {:test_transfer_readiness_waiting, ^peer}, 3_000

    if not controlled? and timing == :during,
      do: close_reporter(speech.capability, binding.session)

    :ok = GenServer.call(peer, :complete_readiness)

    if controlled? do
      assert_receive {:test_sts_source_arm, ^peer, arm}, 2_000
      assert_receive {:vxpipe_transfer_progress, ^attempt, %{phase: :releasing}}, 1_000
      refute_received {:vxpipe_transfer_progress, ^attempt, %{phase: :completed}}
      :ok = TestTransferConnection.complete_source_arm(peer, {:ok, arm.active_epoch})
    end

    assert {:ok, %{"destination" => "billing"}} = Task.await(task, 6_000)

    send(
      context.authority,
      {:vxpipe_platform_effect, context.capability, transfer_context(context),
       :participant_transfer_committed}
    )

    _ = :sys.get_state(context.authority)
    destination = context.destination.participant_id
    speak_to_destination(context, destination)

    assert_receive {:vxpipe_event,
                    %CallEngine.Event.AgentSpeechStarted{participant_id: ^destination}},
                   5_000

    refute_received {:vxpipe_connection_unavailable, _}
  end

  @tag :gap_lost_signal
  test "a replacement connected before attaching still releases the controlled source" do
    verify_attached_source(:ready)
  end

  @tag :gap_lost_signal
  test "a replacement reporter can retire before the room observes its connection" do
    verify_attached_source(:retired)
  end

  @tag :gap_lost_signal
  test "a held release accepts a confirmed reporting gap but never a stale notice" do
    verify_attached_source(:after_release)
  end

  @tag :gap_lost_signal
  test "a transfer that changes the transcript interval replaces the retired session" do
    verify_attached_source(:interval)
  end

  defp verify_attached_source(timing) do
    change = if timing == :interval, do: %{save_transcripts: false}, else: %{}

    ctx =
      morse_room(%{speech_to_speech: %{provider: "morse_code", model: "morse-duplex"}},
        source_control?: true,
        transcript_policy: :selected,
        caller_stt?: true,
        media_policy: %{save_transcripts: true},
        destination_policy: change
      )

    %{pid: peer, speech_to_text: original} =
      :sys.get_state(ctx.authority).connections[ctx.command.connection_id]

    first = :sys.get_state(original.capability).session
    if timing == :interval, do: close_reporter(original.capability, first)
    :ok = GenServer.call(peer, :defer_readiness)
    task = transfer(ctx)
    assert_receive {:test_sts_source_hold, ^peer, hold}, 1_000
    acknowledge_hold(peer, hold)
    assert_receive {:test_transfer_readiness_waiting, ^peer}, 3_000

    state = :sys.get_state(ctx.authority)
    assert state.source_cutover.phase == :held
    current = state.connections[ctx.command.connection_id].speech_to_text

    if timing != :interval do
      refute current.capability == original.capability

      assert {:ok, %{status: :ready, allocation_generation: fresh}} =
               CallEngine.Capability.SpeechToText.input_binding(current.capability)

      refute fresh == first.generation
      # Equivalent to the connection signal arriving before the capability was bound.
      :sys.replace_state(ctx.authority, fn state ->
        %{state | source_cutover: %{state.source_cutover | fresh_stt?: false, stt_ready?: false}}
      end)

      if timing == :retired,
        do: close_reporter(current.capability, :sys.get_state(current.capability).session)

      if timing == :after_release,
        do:
          :sys.replace_state(ctx.authority, &put_in(&1.source_cutover.old_stt_generation, fresh))
    end

    :ok = GenServer.call(peer, :complete_readiness)

    if timing == :after_release do
      await_held_release(ctx.authority, System.monotonic_time(:millisecond) + 2_000)
      live = :sys.get_state(current.capability)
      send(ctx.authority, {:vxpipe_stt_gap, original.capability, live.identity, first.generation})
      send(ctx.authority, {:vxpipe_stt_gap, current.capability, live.identity, first.generation})
      assert :sys.get_state(ctx.authority).source_cutover.phase == :held
      refute_received {:test_sts_source_arm, ^peer, _}
      close_reporter(current.capability, live.session)
    end

    assert_receive {:test_sts_source_arm, ^peer, arm}, 3_000
    :ok = TestTransferConnection.complete_source_arm(peer, {:ok, arm.active_epoch})
    assert {:ok, %{"destination" => "billing"}} = Task.await(task, 4_000)

    assert {:ok, %{allocation_generation: generation}} =
             CallEngine.Capability.SpeechToText.input_binding(current.capability)

    if timing in [:retired, :after_release],
      do: assert(is_nil(generation)),
      else: assert(is_reference(generation) and generation != first.generation)

    assert :sys.get_state(current.ingress).source_epoch == arm.active_epoch
  end

  defp await_held_release(authority, deadline) do
    case :sys.get_state(authority).source_cutover do
      %{phase: :held, release_requested?: true} ->
        :ok

      _waiting ->
        assert System.monotonic_time(:millisecond) < deadline

        receive do
        after
          10 -> await_held_release(authority, deadline)
        end
    end
  end

  @tag :gap_recheck
  test "a replacement recognizer stays closed while the armed source is being verified" do
    ctx =
      morse_room(%{speech_to_speech: %{provider: "morse_code", model: "morse-duplex"}},
        source_control?: true,
        transcript_policy: :selected,
        caller_stt?: true
      )

    original = TestTransferConnection.attachment(ctx.command).media_ingress
    task = transfer(ctx)
    assert_receive {:test_sts_source_hold, peer, hold}, 1_000
    acknowledge_hold(peer, hold)
    assert_receive {:test_sts_source_arm, ^peer, arm}, 4_000
    :ok = GenServer.call(peer, :defer_readiness)
    :ok = TestTransferConnection.complete_source_arm(peer, {:ok, arm.active_epoch})
    assert_receive {:test_transfer_readiness_waiting, ^peer}, 2_000

    state = :sys.get_state(ctx.authority)
    assert state.source_cutover.phase == :armed
    assert state.speech_to_speech_capability.participant_id == ctx.destination.participant_id
    refute is_reference(state.speech_to_speech_capability.input_epoch)
    ingress = TestTransferConnection.attachment(ctx.command).media_ingress
    refute ingress == original
    assert :ok = CallEngine.Media.Ingress.confirm_source_hold(ingress)

    frame = %CallEngine.Media.AudioFrame{
      tenant_id: ctx.command.tenant_id,
      room_id: ctx.command.room_id,
      incarnation_id: ctx.command.incarnation_id,
      participant_id: ctx.command.participant_id,
      connection_id: ctx.command.connection_id,
      track_id: "microphone",
      codec: :linear16,
      sample_rate: 16_000,
      channels: 1,
      sequence_number: 1,
      timestamp: 160,
      payload: <<1, 0>>,
      received_at: System.monotonic_time(:millisecond),
      source_epoch: arm.active_epoch
    }

    assert :ok = CallEngine.Media.Ingress.push(ingress, frame)

    assert %{opening_input_admission: :closed, in_flight: nil, total_bytes: 0} =
             :sys.get_state(ingress)

    refute_received {:vxpipe_transfer_progress, _, %{destination: "billing", phase: :completed}}
    :ok = GenServer.call(peer, :complete_readiness)
    assert {:ok, %{"destination" => "billing"}} = Task.await(task, 4_000)
    assert :sys.get_state(ingress).source_epoch == arm.active_epoch

    assert {:error, :stale_source_epoch} =
             CallEngine.Media.Ingress.push(ingress, %{frame | source_epoch: make_ref()})
  end

  for observed? <- [true, false] do
    @tag :gap_recheck
    test "a transfer to an LLM requires a fresh recognizer with connection observed #{observed?}" do
      verify_required_recognizer(unquote(observed?))
    end
  end

  @tag :retiring_routing
  test "losing the outgoing speech actor during arm cannot revive it on release" do
    ctx = plain_destination()
    task = transfer(ctx)
    assert_receive {:test_sts_source_hold, peer, hold}, 1_000
    acknowledge_hold(peer, hold)
    assert_receive {:test_sts_source_arm, ^peer, arm}, 4_000

    source = ctx.capability
    monitor = Process.monitor(source)
    :ok = ParticipantCapabilitySupervisor.stop_speech_to_speech(source)
    assert_receive {:DOWN, ^monitor, :process, ^source, _}, 2_000
    _ = :sys.get_state(ctx.authority)
    :ok = TestTransferConnection.complete_source_arm(peer, {:ok, arm.active_epoch})
    assert {:ok, %{"destination" => "billing"}} = Task.await(task, 4_000)

    state = :sys.get_state(ctx.authority)
    refute Map.has_key?(state.pending_agent_teardowns, source)
    refute Map.has_key?(state.participant_supervisors, ctx.agent.participant_id)
    assert is_nil(state.speech_to_speech_runtime)
    send_caller_word(ctx, arm.active_epoch)
    assert_receive {:test_agent_runtime_stream, _, request}, 2_000
    assert List.last(request.messages).content =~ "HI"
  end

  defp plain_destination do
    morse_room(
      %{
        llm: %{provider: "fixture", model: "test:scripted"},
        text_to_speech: %{provider: "morse_code", model: "morse"}
      },
      source_control?: true,
      transcript_policy: :selected
    )
  end

  defp assert_retained_tool(ctx, state) do
    source = ctx.capability
    retiring = Map.fetch!(state.pending_agent_teardowns, source)

    assert retiring.completion_bridge ==
             CallEngine.Capability.SpeechToSpeech.Tree.tool_completions(source)

    assert retiring.activation_id == ctx.agent.activation_id
    assert is_nil(state.speech_to_speech_capability)
    assert is_nil(state.speech_to_speech_runtime)
    assert %{held?: true, input_epoch: nil} = :sys.get_state(source)

    assert {:error, :speech_to_speech_unavailable} =
             CallEngine.speech_to_speech_input_configuration(
               TestTransferConnection.attachment(ctx.command)
             )
  end

  @tag :retiring_routing
  test "an ordinary agent hears the caller while a transfer tool still awaits acknowledgement" do
    ctx = plain_destination()
    source = ctx.capability
    monitor = Process.monitor(source)
    bridge = CallEngine.Capability.SpeechToSpeech.Tree.tool_completions(source)
    :ok = :sys.suspend(bridge)

    try do
      assert :ok =
               CallEngine.Capability.SpeechToSpeech.push_text(
                 source,
                 ~s(TOOL transfer {"destination":"billing"})
               )

      assert_receive {:test_sts_source_hold, peer, hold}, 1_000
      acknowledge_hold(peer, hold)
      assert_receive {:test_sts_source_arm, ^peer, arm}, 4_000
      :ok = TestTransferConnection.complete_source_arm(peer, {:ok, arm.active_epoch})
      assert_receive {:vxpipe_event, %CallEngine.Event.ToolCallCompleted{name: "transfer"}}, 5_000
      state = :sys.get_state(ctx.authority)
      assert state.text_capability.participant_id == ctx.destination.participant_id
      assert_retained_tool(ctx, state)
      send_caller_word(ctx, arm.active_epoch)

      assert_receive {:vxpipe_event,
                      %CallEngine.Event.ParticipantTranscription{final: true, text: "HI"}},
                     2_000

      assert_receive {:test_agent_runtime_stream, _, request}, 2_000
      assert List.last(request.messages).content =~ "HI"
      refute_received {:DOWN, ^monitor, :process, ^source, _}
    after
      :sys.resume(bridge)
    end

    assert_receive {:DOWN, ^monitor, :process, ^source, _}, 5_000
    refute Map.has_key?(:sys.get_state(ctx.authority).pending_agent_teardowns, source)
  end

  defp send_caller_word(ctx, epoch) do
    attachment = TestTransferConnection.attachment(ctx.command)
    assert {:ok, config} = CallEngine.Provider.MorseCode.Config.new()
    assert {:ok, pcm} = CallEngine.Provider.MorseCode.Encoder.encode(config, "HI")

    frame = %CallEngine.Media.AudioFrame{
      tenant_id: ctx.command.tenant_id,
      room_id: ctx.command.room_id,
      incarnation_id: ctx.command.incarnation_id,
      participant_id: ctx.command.participant_id,
      connection_id: ctx.command.connection_id,
      track_id: "microphone",
      codec: :linear16,
      sample_rate: 16_000,
      channels: 1,
      sequence_number: 1,
      timestamp: 160,
      source_epoch: epoch,
      payload: pcm,
      received_at: System.monotonic_time(:millisecond)
    }

    assert :ok =
             TestTransferConnection.run(ctx.command, fn ->
               CallEngine.push_audio(attachment, frame)
             end)
  end

  defp complete_agent_transfer(ctx) do
    send(
      ctx.authority,
      {:vxpipe_platform_effect, ctx.capability, transfer_context(ctx),
       :participant_transfer_committed}
    )
  end

  defp verify_required_recognizer(observed?) do
    ctx =
      morse_room(
        %{
          llm: %{provider: "fixture", model: "test:scripted"},
          text_to_speech: %{provider: "morse_code", model: "morse"}
        },
        source_control?: true,
        transcript_policy: :selected
      )

    initial = :sys.get_state(ctx.authority).connections[ctx.command.connection_id].speech_to_text

    assert {:ok, %{reporting: :required}} =
             CallEngine.Capability.SpeechToText.input_binding(initial.capability)

    peer = :sys.get_state(ctx.authority).connections[ctx.command.connection_id].pid
    unless observed?, do: :ok = GenServer.call(peer, :defer_readiness)
    task = transfer(ctx)
    assert_receive {:test_sts_source_hold, ^peer, hold}, 1_000
    acknowledge_hold(peer, hold)

    unless observed? do
      assert_receive {:test_transfer_readiness_waiting, ^peer}, 3_000
      held = :sys.get_state(ctx.authority)
      assert held.speech_to_speech_runtime.participant_id == ctx.agent.participant_id
      assert held.source_cutover.phase == :held

      :sys.replace_state(ctx.authority, fn state ->
        %{state | source_cutover: %{state.source_cutover | fresh_stt?: false, stt_ready?: false}}
      end)

      :ok = GenServer.call(peer, :complete_readiness)
    end

    assert_receive {:test_sts_source_arm, ^peer, arm}, 4_000
    refute_received {:vxpipe_transfer_progress, _, %{destination: "billing", phase: :completed}}
    :ok = TestTransferConnection.complete_source_arm(peer, {:ok, arm.active_epoch})
    assert {:ok, %{"destination" => "billing"}} = Task.await(task, 4_000)
    latest = :sys.get_state(ctx.authority)
    current = latest.connections[ctx.command.connection_id].speech_to_text
    refute current.capability == initial.capability
    assert :sys.get_state(current.ingress).source_epoch == arm.active_epoch

    assert {:ok, %{reporting: :required, status: :ready}} =
             CallEngine.Capability.SpeechToText.input_binding(current.capability)

    assert latest.text_capability.participant_id == ctx.destination.participant_id
  end

  for fault <- [:new_generation, :arm_rejected, :deadline] do
    @tag :gap_recheck
    test "a delayed arm cannot complete a transfer after #{fault}" do
      fail_delayed_arm(unquote(fault))
    end
  end

  defp fail_delayed_arm(fault) do
    ctx =
      morse_room(%{speech_to_speech: %{provider: "morse_code", model: "morse-duplex"}},
        source_control?: true,
        transcript_policy: :selected,
        caller_stt?: true
      )

    state = :sys.get_state(ctx.authority)
    speech = state.connections[ctx.command.connection_id].speech_to_text
    close_reporter(speech.capability, :sys.get_state(speech.capability).session)
    monitor = Process.monitor(ctx.authority)
    task = transfer(ctx)
    assert_receive {:test_sts_source_hold, peer, hold}, 1_000
    acknowledge_hold(peer, hold)
    assert_receive {:test_sts_source_arm, ^peer, arm}, 3_000
    pending = :sys.get_state(ctx.authority).pending_participant_transfer

    case fault do
      :new_generation ->
        :ok = GenServer.call(peer, :renew_readiness)
        :ok = TestTransferConnection.complete_source_arm(peer, {:ok, arm.active_epoch})

      :arm_rejected ->
        :ok = TestTransferConnection.complete_source_arm(peer, {:error, :deadline_elapsed})

      :deadline ->
        send(ctx.authority, {:vxpipe_participant_transfer_deadline, pending.task.ref})
    end

    assert {:error, :unavailable} = Task.await(task, 2_000)
    assert_receive {:DOWN, ^monitor, :process, _, :handoff_release_failed}, 2_000
    refute_received {:vxpipe_transfer_progress, _, %{phase: :completed, destination: "billing"}}
  end

  defp acknowledge_hold(peer, hold) do
    receipt = %{
      attachment: hold.attachment,
      token: hold.token,
      receiver: self(),
      old_epoch: make_ref(),
      held_epoch: make_ref()
    }

    :ok = TestTransferConnection.complete_source_hold(peer, {:ok, receipt})
  end

  defp close_reporter(capability, session) do
    send(capability, {:vxpipe_speech_closed, session, :provider_failed})

    assert {:ok, %{allocation_generation: nil}} =
             CallEngine.Capability.SpeechToText.input_binding(capability)
  end

  for allowed? <- [true, false] do
    @tag :selected_caller
    @tag :caller_boundary
    test "an ordinary transfer target receives only newly authorized caller text with access #{allowed?}" do
      policy =
        if unquote(allowed?),
          do: %{save_transcripts: false},
          else: %{save_transcripts: true, transcript_routes: %{}}

      context =
        morse_room(
          %{
            llm: %{provider: "fixture", model: "test:scripted"},
            text_to_speech: %{provider: "morse_code", model: "morse"}
          },
          transcript_policy: :selected,
          media_policy: policy
        )

      late = start_recognition(context, "Before")
      assert {:ok, %{"destination" => "billing"}} = Task.await(transfer(context, :sts), 5_000)

      send(
        context.authority,
        {:vxpipe_platform_effect, context.capability, transfer_context(context),
         :participant_transfer_committed}
      )

      send(context.authority, late)
      state = :sys.get_state(context.authority)
      assert state.text_capability.participant_id == context.destination.participant_id
      assert state.agent_turns == %{}
      refute_received {:test_agent_runtime_stream, _, _}
      finish = start_recognition(context, "After")
      send(context.authority, finish)
      state = :sys.get_state(context.authority)

      if unquote(allowed?) do
        assert_receive {:test_agent_runtime_stream, _, request}, 2000
        assert List.last(request.messages).content =~ "After"
      else
        assert state.agent_turns == %{}
        refute_received {:test_agent_runtime_stream, _, _}
      end

      refute_received {:vxpipe_event,
                       %CallEngine.Event.ParticipantTranscription{final: true, text: "Before"}}
    end
  end

  defp start_recognition(context, text) do
    alias CallEngine.Provider.SpeechToText.Signal
    state = :sys.get_state(context.authority)
    stt = state.connections[context.command.connection_id].speech_to_text.capability
    %{identity: identity, policy_revision: revision, session: session} = :sys.get_state(stt)

    signal = %Signal{
      kind: :turn_started,
      provider_sequence: 1,
      allocation_generation: session.generation,
      turn_ref: make_ref(),
      policy_revision: revision,
      provider_turn_index: 0,
      text: ""
    }

    send(context.authority, {:vxpipe_stt_signal, stt, identity, signal})
    assert_receive {:vxpipe_event, %CallEngine.Event.ParticipantTurnStarted{}}, 2_000

    {:vxpipe_stt_signal, stt, identity,
     %{signal | provider_sequence: 2, kind: :turn_ended, text: text}}
  end

  test "compiled Morse transfer commits and tears down the source session" do
    context = room("test:scripted")
    provider = context.provider
    capability = context.capability
    authority = context.authority
    provider_monitor = Process.monitor(provider)
    capability_monitor = Process.monitor(capability)
    task = transfer(context)

    assert {:ok, %{"status" => "completed", "destination" => "billing"}} =
             Task.await(task, 5_000)

    send(context.authority, {
      :vxpipe_platform_effect,
      context.capability,
      transfer_context(context),
      :participant_transfer_committed
    })

    assert_receive {:DOWN, ^provider_monitor, :process, ^provider, _}, 5_000
    assert_receive {:DOWN, ^capability_monitor, :process, ^capability, _}, 5_000
    _ = :sys.get_state(authority)
  end

  test "failed compiled Morse transfer releases the original session" do
    context = room("test:unavailable")
    provider_monitor = Process.monitor(context.provider)
    task = transfer(context)

    assert {:error, :unavailable} = Task.await(task, 5_000)
    _ = :sys.get_state(context.authority)
    assert Session.provider(:sys.get_state(context.capability).session) == context.provider
    refute_received {:DOWN, ^provider_monitor, :process, _, _}
    refute :sys.get_state(context.provider).held?
    assert_source_resumed(context)

    connection = :sys.get_state(context.authority).connections[context.command.connection_id]
    generation = connection.output_generation
    assert generation > 0

    assert_receive {:test_audio_output, _,
                    %{audio_scope: :conversation, output_generation: ^generation}},
                   2_000
  end

  test "an STS transfer tool call commits and tears down its compiled source" do
    context = room("test:scripted")
    provider_monitor = Process.monitor(context.provider)
    capability_monitor = Process.monitor(context.capability)

    assert :ok =
             Vxpipe.CallEngine.Capability.SpeechToSpeech.push_text(
               context.capability,
               ~s(TOOL transfer {"destination":"billing"})
             )

    assert_receive {:vxpipe_event, %Vxpipe.CallEngine.Event.ToolCallStarted{name: "transfer"}},
                   2_000

    assert_receive {:vxpipe_event, %Vxpipe.CallEngine.Event.ToolCallCompleted{name: "transfer"}},
                   5_000

    assert_receive {:DOWN, ^provider_monitor, :process, _, _}, 5_000
    assert_receive {:DOWN, ^capability_monitor, :process, _, _}, 5_000
  end

  test "a failed STS transfer tool call releases the same compiled session" do
    context = room("test:unavailable")
    provider_monitor = Process.monitor(context.provider)

    assert :ok =
             Vxpipe.CallEngine.Capability.SpeechToSpeech.push_text(
               context.capability,
               ~s(TOOL transfer {"destination":"billing"})
             )

    assert_receive {:vxpipe_event, %Vxpipe.CallEngine.Event.ToolCallStarted{name: "transfer"}},
                   2_000

    assert_receive {:vxpipe_event, %Vxpipe.CallEngine.Event.ToolCallFailed{name: "transfer"}},
                   5_000

    assert Session.provider(:sys.get_state(context.capability).session) == context.provider
    refute_received {:DOWN, ^provider_monitor, :process, _, _}
    refute :sys.get_state(context.provider).held?
    assert_source_resumed(context)
  end

  test "a GPT-Live provider-originated transfer commits and tears down its compiled source" do
    context = gpt_live_room("test:scripted")
    provider = context.provider
    capability = context.capability
    authority = context.authority
    provider_monitor = Process.monitor(provider)
    capability_monitor = Process.monitor(capability)
    wire = context.wire
    wire_monitor = Process.monitor(wire)

    push_caller_audio(context)
    deliver_transfer(context.wire)

    assert_receive {:vxpipe_event, %Vxpipe.CallEngine.Event.ToolCallStarted{name: "transfer"}},
                   2_000

    assert_receive {:test_gpt_live_control, ^wire,
                    %{"type" => "session.input_audio.mute", "event_id" => event_id}},
                   2_000

    TestGPTLiveTransport.deliver_sync(wire, %{
      "type" => "session.input_audio.muted",
      "client_event_id" => event_id
    })

    assert_receive {:vxpipe_event, %Vxpipe.CallEngine.Event.ToolCallCompleted{name: "transfer"}},
                   5_000

    assert_receive {:DOWN, ^provider_monitor, :process, ^provider, _}, 5_000
    assert_receive {:DOWN, ^capability_monitor, :process, ^capability, _}, 5_000
    assert_receive {:DOWN, ^wire_monitor, :process, ^wire, _}, 5_000
    refute_received {:test_gpt_live_control, ^wire, %{"type" => "session.input_audio.unmute"}}

    assert :sys.get_state(authority).text_capability.participant_id ==
             context.destination.participant_id
  end

  test "interrupting GPT-Live during retained silence publishes and reseeds no words" do
    context = gpt_live_room("test:unavailable")
    push_caller_audio(context)
    wire = context.wire
    gpt_audio(wire, 300, 0)
    gpt_audio(wire, 200, 4096)
    assert_receive {:test_audio_output, sink, %{audio_scope: :conversation} = first}, 2_000
    samples = div(first.sample_rate * 20, 1_000)
    assert binary_part(first.payload, 0, samples * 2) == :binary.copy(<<0, 0>>, samples)
    gpt_caption(wire, "Hello", 300, 500)
    gpt_audio(wire, 800, 0)
    turn = first.correlation_id
    assert_receive {:test_audio_output_finish, ^sink, ^turn}, 2_000
    :ok = TestAudioOutputSink.playback_started(sink)
    :ok = TestAudioOutputSink.playback_progress(sink, 20, 1_300)
    assert {:ok, 20} = CallEngine.Capability.SpeechToSpeech.interrupt(context.capability)
    assert_receive {:vxpipe_event, %CallEngine.Event.AgentTurnInterrupted{played_ms: 20}}, 2_000
    refute_received {:vxpipe_event, %CallEngine.Event.TextOutput{}}
    assert reseeded_replies(context) == []
  end

  test "a delayed GPT-Live caption cannot replace the next spoken reply on reconnect" do
    context = gpt_live_room("test:unavailable")
    push_caller_audio(context)
    wire = context.wire
    gpt_audio(wire, 200, 4096)

    assert_receive {:test_audio_output, sink,
                    %{audio_scope: :conversation, correlation_id: first}},
                   2_000

    gpt_caption(wire, "Thank", 0, 100)
    gpt_audio(wire, 800, 0)
    assert_receive {:test_audio_output_finish, ^sink, ^first}, 2_000
    :ok = TestAudioOutputSink.playback_started(sink)
    :ok = TestAudioOutputSink.playback_progress(sink, 1_000, 1_000)
    :ok = TestAudioOutputSink.playback_completed(sink)
    assert_receive {:vxpipe_event, %CallEngine.Event.TextOutput{text: "Thank"}}, 2_000
    assert_receive {:vxpipe_event, %CallEngine.Event.AgentTurnCompleted{}}, 2_000

    gpt_audio(wire, 200, 8192)

    assert_receive {:test_audio_output, ^sink,
                    %{audio_scope: :conversation, correlation_id: next}}
                   when next != first,
                   2_000

    gpt_caption(wire, " you.", 100, 200)
    gpt_caption(wire, "Bye.", 1_000, 1_200)
    gpt_audio(wire, 800, 0)
    assert_receive {:test_audio_output_finish, ^sink, ^next}, 2_000
    :ok = TestAudioOutputSink.playback_started(sink)
    :ok = TestAudioOutputSink.playback_progress(sink, 40, 1_000)
    assert {:ok, 40} = CallEngine.Capability.SpeechToSpeech.interrupt(context.capability)
    assert_receive {:vxpipe_event, %CallEngine.Event.AgentTurnInterrupted{played_ms: 40}}, 2_000
    assert_received {:vxpipe_event, %CallEngine.Event.TextOutput{text: text}}
    assert text == "Bye."
    assert reseeded_replies(context) == ["Thank", "Bye."]
  end

  defp gpt_audio(wire, ms, sample) do
    pcm = :binary.copy(<<sample::signed-little-16>>, 24 * ms)

    TestGPTLiveTransport.deliver_sync(wire, %{
      "type" => "session.output_audio.delta",
      "delta" => Base.encode64(pcm)
    })
  end

  defp gpt_caption(wire, text, start_ms, end_ms) do
    TestGPTLiveTransport.deliver_sync(wire, %{
      "type" => "session.output_transcript.delta",
      "delta" => text,
      "start_ms" => start_ms,
      "end_ms" => end_ms
    })
  end

  defp reseeded_replies(context) do
    _ = :sys.get_state(context.authority)
    _ = :sys.get_state(context.capability)
    TestGPTLiveTransport.disconnect(context.wire)
    assert_receive {:test_gpt_live_started, replacement, _}, 2_000

    assert_receive {:test_gpt_live_control, ^replacement,
                    %{"type" => "session.start", "session" => seed}},
                   2_000

    for %{"role" => "assistant", "content" => [%{"type" => "output_text", "text" => text}]} <-
          seed["input"] || [],
        do: text
  end

  test "a failed GPT-Live provider-originated transfer releases the same socket" do
    context = gpt_live_room("test:unavailable")
    provider_monitor = Process.monitor(context.provider)
    authority = context.authority
    authority_monitor = Process.monitor(authority)
    wire = context.wire

    push_caller_audio(context)
    deliver_transfer(context.wire)

    assert_receive {:vxpipe_event, %Vxpipe.CallEngine.Event.ToolCallStarted{name: "transfer"}},
                   2_000

    assert_receive {:test_gpt_live_control, ^wire,
                    %{"type" => "session.input_audio.mute", "event_id" => mute_id}},
                   2_000

    TestGPTLiveTransport.deliver_sync(wire, %{
      "type" => "session.input_audio.muted",
      "client_event_id" => mute_id
    })

    assert_receive {:test_gpt_live_control, ^wire,
                    %{"type" => "session.input_audio.unmute", "event_id" => unmute_id}},
                   5_000

    TestGPTLiveTransport.deliver_sync(wire, %{
      "type" => "session.input_audio.unmuted",
      "client_event_id" => unmute_id
    })

    assert_receive {:vxpipe_event, %Vxpipe.CallEngine.Event.ToolCallFailed{name: "transfer"}},
                   5_000

    assert_receive {:test_gpt_live_control, ^wire,
                    %{
                      "type" => "response.item.create",
                      "item" => %{
                        "type" => "function_call_output",
                        "call_id" => "t1",
                        "output" => output
                      }
                    }},
                   5_000

    assert %{"error" => "tool_failed"} = JSON.decode!(output)

    assert_receive {:test_gpt_live_control, ^wire, %{"type" => "response.create"}}, 5_000

    assert Session.provider(:sys.get_state(context.capability).session) == context.provider
    refute_received {:DOWN, ^provider_monitor, :process, _, _}
    refute_received {:DOWN, ^authority_monitor, :process, _, _}
    refute :sys.get_state(context.provider).held?
    assert_gpt_live_resumed(context)
    _ = :sys.get_state(authority)
  end

  defp speak_to_destination(context, destination) do
    attachment = TestTransferConnection.attachment(context.command)
    assert {:ok, config} = Vxpipe.CallEngine.Provider.MorseCode.Config.new()
    assert {:ok, pcm} = Vxpipe.CallEngine.Provider.MorseCode.Encoder.encode(config, "HI")
    chunks = for <<chunk::binary-size(320) <- pcm>>, do: chunk

    capability =
      ParticipantCapabilitySupervisor.whereis_speech_to_speech(
        context.plan.tenant_id,
        context.plan.room_id,
        destination
      )

    for {chunk, sequence} <- Enum.with_index(chunks) do
      frame =
        struct!(
          Vxpipe.CallEngine.Media.AudioFrame,
          Map.merge(
            Map.take(context.command, [
              :tenant_id,
              :room_id,
              :incarnation_id,
              :participant_id,
              :connection_id
            ]),
            %{
              track_id: "microphone",
              codec: :linear16,
              sample_rate: 16_000,
              channels: 1,
              sequence_number: sequence,
              timestamp: sequence * 160,
              payload: chunk,
              received_at: System.monotonic_time(:millisecond)
            }
          )
        )

      assert :ok =
               TestTransferConnection.run(context.command, fn ->
                 CallEngine.push_speech_to_speech_audio(attachment, frame)
               end)

      _ = :sys.get_state(capability)
    end
  end

  defp room(%{} = capabilities), do: morse_room(capabilities)

  defp room(model) do
    morse_room(%{
      llm: %{provider: "fixture", model: model},
      text_to_speech: %{provider: "morse_code", model: "morse"}
    })
  end

  defp transfer(context, origin \\ nil) do
    prefix = if Map.has_key?(context, :to_key), do: "onward-transfer", else: "sts-transfer"

    request = %Request{
      request_origin: origin,
      tenant_id: context.plan.tenant_id,
      room_id: context.plan.room_id,
      incarnation_id: context.opened.incarnation_id,
      source_flow_key: Map.get(context, :from_key, "assistant"),
      source_participant_id: context.agent.participant_id,
      source_activation_id: context.agent.activation_id,
      source_capability: context.capability,
      caller_participant_id: context.caller.participant_id,
      connection_id: context.command.connection_id,
      command_id: "#{prefix}-command",
      correlation_id: "#{prefix}-turn",
      tool_call_id: "#{prefix}-tool",
      destination_flow_key: Map.get(context, :to_key, "billing"),
      destination_participant_id: context.destination.participant_id,
      reason: nil
    }

    supervisor = start_supervised!({Task.Supervisor, []}, id: make_ref())
    Task.Supervisor.async(supervisor, fn -> RoomAuthority.transfer(request) end)
  end

  defp transfer_context(context) do
    %ToolContext{
      tenant_id: context.plan.tenant_id,
      room_id: context.plan.room_id,
      incarnation_id: context.opened.incarnation_id,
      agent_participant_id: context.agent.participant_id,
      source_participant_id: context.caller.participant_id,
      connection_id: context.command.connection_id,
      command_id: "sts-transfer-command",
      correlation_id: "sts-transfer-turn",
      tool_call_id: "sts-transfer-tool"
    }
  end

  defp assert_source_resumed(context) do
    # Tool terminal publication precedes result delivery and hold settlement in
    # the same authority callback. Wait for that callback before new input.
    _ = :sys.get_state(context.authority)
    assert :ok = Vxpipe.CallEngine.Capability.SpeechToSpeech.push_text(context.capability, "HI")
    _ = :sys.get_state(context.provider)
  end

  defp gpt_live_room(destination_model) do
    configure_openai_provider()
    speech = %{provider: "openai", model: "gpt-live-1", options: %{}}

    source = %{
      schema_version: Flow.schema_version(),
      wait_sounds: %{call_setup: nil},
      incoming_call: %{caller: "caller", handled_by: "assistant"},
      defaults: %{
        model_type: "speech_to_speech",
        capabilities: %{speech_to_text: %{provider: "morse_code", model: "morse"}}
      },
      participants: %{
        "caller" => %{
          type: "human",
          connection: %{service: "web", mode: "receive", admission: "start_call"}
        },
        "assistant" => %{
          type: "agent",
          prompt: "Answer the caller.",
          tools: %{},
          transfers: ["billing"],
          first_message: %{mode: "wait_for_input"},
          capabilities: %{speech_to_speech: speech}
        },
        "billing" => %{
          type: "agent",
          prompt: "Handle billing.",
          tools: %{},
          transfers: [],
          first_message: %{mode: "wait_for_input"},
          model_type: "llm",
          capabilities: %{
            llm: %{provider: "fixture", model: destination_model},
            text_to_speech: %{provider: "morse_code", model: "morse"}
          }
        }
      }
    }

    assert {:ok, spec} = Flow.new(source, resource_id: "sts-transfer", revision: 1)

    assert {:ok, invocation} =
             CallInvocation.new(
               %{flow: %{id: "sts-transfer", revision: 1}, transport: %{type: "web"}},
               tenant_id: @tenant,
               actor_id: "actor-sts-transfer"
             )

    assert {:ok, plan} = FlowCompiler.compile(spec, invocation, %{host_tools: %{}})
    caller = Map.fetch!(plan.participants, "caller")
    agent = Map.fetch!(plan.participants, "assistant")
    destination = Map.fetch!(plan.participants, "billing")
    sink = start_supervised!({TestAudioOutputSink, observer: self()})

    bindings = %{{@tenant, "openai", "default"} => %{"api_key" => "synthetic-test-key"}}

    assert {:ok, opened} =
             TestCallStartup.start_call(plan,
               credential_source: {TestTenantCredentialSource, {:await, self(), bindings}}
             )

    [{authority, _}] = Registry.lookup(CallEngine.RoomRegistry, {plan.tenant_id, plan.room_id})

    assert {:ok, command} =
             AttachConnection.new(
               tenant_id: plan.tenant_id,
               actor_id: plan.actor_id,
               room_id: plan.room_id,
               incarnation_id: opened.incarnation_id,
               participant_id: caller.participant_id,
               connection_id: "source-#{System.unique_integer([:positive])}",
               deadline: DateTime.add(DateTime.utc_now(), 5, :second)
             )

    track = %{
      track_id: "microphone",
      codec: :linear16,
      sample_rate: 24_000,
      channels: 1
    }

    assert {:ok, attachment} = TestTransferConnection.attach(command, sink, input_track: track)

    TestCallStartup.install_sts_fixture(authority,
      wire_module: TestGPTLiveTransport,
      wire_options: [observer: self()]
    )

    assert_receive {:test_gpt_live_started, wire, _connection}, 5_000

    assert_receive {:test_gpt_live_control, ^wire, %{"type" => "session.start"}}, 5_000

    TestGPTLiveTransport.deliver_sync(wire, %{
      "type" => "session.started",
      "session" => %{"id" => "s"}
    })

    TestCallStartup.await_ready(plan.room_id)

    capability =
      ParticipantCapabilitySupervisor.whereis_speech_to_speech(
        plan.tenant_id,
        plan.room_id,
        agent.participant_id
      )

    assert is_pid(capability)

    %{
      plan: plan,
      opened: opened,
      command: command,
      attachment: attachment,
      authority: authority,
      caller: caller,
      agent: agent,
      destination: destination,
      capability: capability,
      provider: Session.provider(:sys.get_state(capability).session),
      wire: wire
    }
  end

  defp push_caller_audio(context, sequence \\ 0) do
    wire = context.wire

    frame = %Vxpipe.CallEngine.Media.AudioFrame{
      tenant_id: context.command.tenant_id,
      room_id: context.command.room_id,
      incarnation_id: context.command.incarnation_id,
      participant_id: context.command.participant_id,
      connection_id: context.command.connection_id,
      track_id: "microphone",
      codec: :linear16,
      sample_rate: 24_000,
      channels: 1,
      sequence_number: sequence,
      timestamp: sequence * 160,
      payload: <<1, 0>>,
      received_at: System.monotonic_time(:millisecond)
    }

    assert :ok =
             TestTransferConnection.run(context.command, fn ->
               CallEngine.push_speech_to_speech_audio(context.attachment, frame)
             end)

    assert_receive {:test_gpt_live_control, ^wire, %{"type" => "session.input_audio.append"}},
                   2_000

    _ = :sys.get_state(context.provider)
  end

  defp assert_gpt_live_resumed(context) do
    push_caller_audio(context, 1)
  end

  defp deliver_transfer(wire) do
    TestGPTLiveTransport.deliver_sync(wire, %{
      "type" => "session.delegation.created",
      "delegation" => %{"id" => "d1", "target" => "responses", "response_id" => "r1"}
    })

    TestGPTLiveTransport.deliver_sync(wire, %{
      "type" => "response.event",
      "delegation_id" => "d1",
      "event" => %{
        "type" => "response.output_item.done",
        "item" => %{
          "type" => "function_call",
          "status" => "completed",
          "call_id" => "t1",
          "name" => "transfer",
          "arguments" => ~s({"destination":"billing"})
        }
      }
    })

    TestGPTLiveTransport.deliver_sync(wire, %{
      "type" => "response.event",
      "delegation_id" => "d1",
      "event" => %{"type" => "response.completed", "response" => %{"id" => "r1"}}
    })
  end

  defp configure_openai_provider do
    settings = Application.fetch_env!(:vxpipe_call_engine, CallEngine.Application)
    speech = [providers: %{GPTLiveSession => [enabled: true]}]

    Application.put_env(
      :vxpipe_call_engine,
      CallEngine.Application,
      Keyword.put(settings, :speech_to_speech, speech)
    )
  end
end
