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

      # The transport readiness request can precede the recognizer connection.
      deadline = state.pending_participant_transfer.deadline_ms
      fresh = await_replacement(current.capability, deadline)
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

  @tag :gap_recheck
  test "a connecting recognizer is rechecked under the same transfer hold and deadline" do
    verify_required_recognizer(true,
      connect_during_read?: true,
      media_policy: %{record_audio: true}
    )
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

  defp plain_destination(mode \\ nil) do
    morse_room(
      %{
        llm: %{provider: "fixture", model: "test:scripted"},
        text_to_speech: %{provider: "morse_code", model: "morse"}
      },
      source_control?: true,
      transcript_policy: :selected,
      turn_control: mode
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
    verify_retiring_speech(nil)
  end

  defp verify_retiring_speech(mode) do
    ctx = plain_destination(mode)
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

  for mode <- ["external", "hybrid"] do
    @tag :activity_transfer
    test "#{mode} caller control does not delay the new agent while the old tool settles" do
      verify_retiring_speech(unquote(mode))
    end

    @tag :activity_transfer
    test "#{mode} caller input survives a recording change after a transfer" do
      after_speech_transfer(:retired, unquote(mode))
    end

    @tag :activity_transfer
    @tag :tool_rollback
    test "#{mode} rollback settles the initiating tool once and reopens the same speech actor" do
      verify_activity_rollback(unquote(mode))
    end

    for outcome <- [:rollback, :duplex] do
      @tag :activity_transfer
      test "#{mode} transfer to #{outcome} retires old activity evidence" do
        verify_activity_handoff(unquote(mode), unquote(outcome))
      end
    end
  end

  @tag :activity_transfer
  @tag :activity_boundary
  test "a caller keypad request can hand off an idle external source" do
    ctx = plain_destination("external")

    assert {:ok, :started} =
             CallEngine.keypad_input(
               @tenant,
               ctx.plan.room_id,
               ctx.opened.incarnation_id,
               ctx.caller.participant_id,
               "6",
               %{source: :media_stream, event_id: "external:1"}
             )

    assert_receive {:test_sts_source_hold, peer, hold}, 1_000
    acknowledge_hold(peer, hold)
    assert_receive {:test_sts_source_arm, ^peer, arm}, 4_000
    :ok = TestTransferConnection.complete_source_arm(peer, {:ok, arm.active_epoch})

    assert_receive {:vxpipe_transfer_progress, _, %{phase: :completed, destination: "billing"}},
                   3_000

    send_caller_word(ctx, arm.active_epoch)
    assert_receive {:test_agent_runtime_stream, _, request}, 2_000
    assert List.last(request.messages).content =~ "HI"
  end

  for fault <- [:unregistered_tool, :open_turn, :dirty, :overlap, :rejected] do
    @tag :activity_transfer
    @tag :activity_boundary
    @tag capture_log: true
    test "a hybrid caller cannot be released after #{fault} during transfer" do
      verify_unsafe_activity_transfer(unquote(fault))
    end
  end

  defp verify_unsafe_activity_transfer(fault) do
    ctx = plain_destination("hybrid")
    actor = Process.monitor(ctx.capability)
    room = Process.monitor(ctx.authority)

    if fault == :dirty do
      # Real audio reached the decoder, but no recognizer endpoint has
      # closed this turn. A later text command cannot prove it idle.
      speak_to_destination(ctx, ctx.agent.participant_id)
      assert :sys.get_state(ctx.provider).input_dirty?
    end

    authority = ctx.authority
    capability = ctx.capability
    :erlang.trace(authority, true, [:send])
    task = unsafe_transfer(ctx, fault)
    assert_receive {:test_sts_source_hold, peer, hold}, 1_000

    assert_receive {:vxpipe_transfer_progress, attempt,
                    %{destination: "billing", phase: :preparing}},
                   1_000

    if fault == :overlap do
      :sys.replace_state(ctx.authority, &RoomAuthority.SpeechToSpeech.hold(&1, :policy))
    end

    if fault == :rejected do
      :ok = TestTransferConnection.complete_source_hold(peer, {:error, :stale_attachment})
    else
      acknowledge_hold(peer, hold)
    end

    assert_receive {:DOWN, ^actor, :process, _, _}, 2_000
    assert {:error, :unavailable} = Task.await(task, 4_000)
    assert_receive {:DOWN, ^room, :process, _, :handoff_recovery_failed}, 3_000
    refute_received {:test_sts_source_arm, ^peer, _}

    assert_receive {:vxpipe_transfer_progress, ^attempt,
                    %{destination: "billing", phase: :failed}},
                   1_000

    refute_received {:vxpipe_transfer_progress, ^attempt, %{phase: :completed}}

    await_transfer_trace(authority)
    if fault == :open_turn, do: refute_activity_hold(authority, capability)

    if fault in [:unregistered_tool, :open_turn, :overlap] do
      assert_received {:trace, ^authority, :send, {:"$gen_call", _, :hold}, ^capability}
    end

    refute_received {:trace, ^authority, :send, {:"$gen_call", _, :hold}, ^capability}
  end

  defp unsafe_transfer(ctx, :open_turn) do
    connection =
      Map.fetch!(:sys.get_state(ctx.authority).connections, ctx.command.connection_id)

    stt = connection.speech_to_text.capability
    assert {:ok, binding} = CallEngine.Capability.SpeechToText.input_binding(stt)

    onset = %{
      activity_signal(binding.activity_origin)
      | text: "HI",
        provider_turn_index: 0,
        policy_revision: binding.resource.policy_interval
    }

    send(ctx.authority, {:vxpipe_stt_signal, stt, binding.identity, onset})
    turn = :sys.get_state(ctx.authority).speech_to_speech_capability.activity_turn
    assert turn.turn_ref == onset.turn_ref

    # An unsolicited engine transfer fails before taking the microphone.
    assert {:error, :rejected} = Task.await(transfer(ctx))
    state = :sys.get_state(ctx.authority)
    assert state.speech_to_speech_capability.activity_turn.turn_ref == onset.turn_ref
    assert is_nil(state.pending_participant_transfer)
    assert is_nil(state.source_cutover)
    authority = ctx.authority
    capability = ctx.capability
    await_transfer_trace(authority)
    refute_received {:test_sts_source_hold, _, _}
    refute_received {:trace, ^authority, :send, {:"$gen_call", _, :hold}, ^capability}
    refute_activity_hold(authority, capability)

    # An explicitly requested transfer still cannot preserve an open turn.
    transfer(ctx, :caller)
  end

  defp unsafe_transfer(ctx, :unregistered_tool), do: transfer(ctx, :sts)
  defp unsafe_transfer(ctx, _fault), do: transfer(ctx)

  defp await_transfer_trace(authority) do
    delivered = :erlang.trace_delivered(authority)
    assert_receive {:trace_delivered, ^authority, ^delivered}
  end

  defp refute_activity_hold(authority, capability) do
    refute_received {:trace, ^authority, :send,
                     {:"$gen_call", _, {:hold, {:activity_transfer, _}}}, ^capability}
  end

  defp verify_activity_rollback(mode) do
    ctx =
      morse_room(
        %{
          llm: %{provider: "fixture", model: "test:unavailable"},
          text_to_speech: %{provider: "morse_code", model: "morse"}
        },
        source_control?: true,
        transcript_policy: :selected,
        turn_control: mode,
        media_policy: %{save_transcripts: true}
      )

    epoch = :sys.get_state(ctx.authority).speech_to_speech_capability.input_epoch

    assert :ok =
             CallEngine.Capability.SpeechToSpeech.push_text(
               ctx.capability,
               ~s(TOOL transfer {"destination":"billing"})
             )

    assert_receive {:vxpipe_event,
                    %CallEngine.Event.ToolCallStarted{name: "transfer", tool_call_id: call}},
                   2_000

    assert_receive {:test_sts_source_hold, peer, hold}, 1_000
    acknowledge_hold(peer, hold)
    assert_receive {:test_sts_source_arm, ^peer, arm}, 4_000
    :ok = TestTransferConnection.complete_source_arm(peer, {:ok, arm.active_epoch})
    assert_receive {:vxpipe_event, %CallEngine.Event.ToolCallFailed{tool_call_id: ^call}}, 3_000
    current = :sys.get_state(ctx.authority)
    assert current.speech_to_speech_capability.pid == ctx.capability
    assert is_reference(current.speech_to_speech_capability.input_epoch)
    refute current.speech_to_speech_capability.input_epoch == epoch
    assert Session.provider(:sys.get_state(ctx.capability).session) == ctx.provider
    assert :sys.get_state(ctx.provider).pending_tools == %{}
    agent = current.speech_to_speech_capability.participant_id
    speak_to_destination(ctx, agent)
    send_caller_word(ctx, arm.active_epoch)
    caller = ctx.caller.participant_id

    assert_receive {:vxpipe_event,
                    %CallEngine.Event.ParticipantTranscription{
                      participant_id: ^caller,
                      final: true,
                      text: "HI"
                    }},
                   2_000

    assert_receive {:vxpipe_event, %CallEngine.Event.AgentSpeechStarted{participant_id: ^agent}},
                   3_000

    assert_receive {:test_audio_output, _,
                    %{audio_scope: :conversation, output_generation: generation}},
                   2_000

    assert generation > 0

    refute_received {:vxpipe_event, %CallEngine.Event.ToolCallFailed{tool_call_id: ^call}}
    refute_received {:vxpipe_event, %CallEngine.Event.ToolCallCompleted{tool_call_id: ^call}}
  end

  defp verify_activity_handoff(mode, outcome) do
    alias CallEngine.Capability.SpeechToText
    alias CallEngine.RoomAuthority.SpeechToSpeech.ActivityControl

    destination =
      case outcome do
        :rollback ->
          %{
            llm: %{provider: "fixture", model: "test:unavailable"},
            text_to_speech: %{provider: "morse_code", model: "morse"}
          }

        :duplex ->
          %{speech_to_speech: %{provider: "morse_code", model: "morse-duplex"}}
      end

    ctx =
      morse_room(destination,
        caller_stt?: true,
        source_control?: true,
        transcript_policy: :selected,
        turn_control: mode,
        media_policy: %{save_transcripts: true}
      )

    id = ctx.command.connection_id
    before = :sys.get_state(ctx.authority)
    speech = before.connections[id].speech_to_text
    assert {:ok, %{activity_origin: origin}} = SpeechToText.input_binding(speech.capability)
    prior = activity_signal(origin)
    epoch = before.speech_to_speech_capability.input_epoch
    task = transfer(ctx)
    assert_receive {:test_sts_source_hold, peer, hold}, 1_000
    held = :sys.get_state(ctx.authority)
    assert %{pid: actor, input_epoch: nil} = held.speech_to_speech_capability
    assert actor == ctx.capability
    assert ActivityControl.start(held, id, prior) == held
    acknowledge_hold(peer, hold)
    assert_receive {:test_sts_source_arm, ^peer, arm}, 4_000
    :ok = TestTransferConnection.complete_source_arm(peer, {:ok, arm.active_epoch})

    case outcome do
      :rollback ->
        assert {:error, :unavailable} = Task.await(task, 4_000)

      :duplex ->
        assert {:ok, %{"destination" => "billing"}} = Task.await(task, 4_000)
        complete_agent_transfer(ctx)
    end

    current = :sys.get_state(ctx.authority)
    active = current.speech_to_speech_capability
    assert is_reference(active.input_epoch)
    refute active.input_epoch == epoch
    input = current.connections[id].speech_to_text
    assert {:ok, binding} = SpeechToText.input_binding(input.capability)
    assert is_reference(binding.allocation_generation)
    refute binding.allocation_generation == prior.allocation_generation
    assert ActivityControl.start(current, id, prior) == current

    if outcome == :rollback do
      assert active.pid == ctx.capability
      fresh = activity_signal(binding.activity_origin)
      started = ActivityControl.start(current, id, fresh)

      assert started.speech_to_speech_capability.activity_turn.generation ==
               fresh.allocation_generation

      late = %{prior | turn_ref: fresh.turn_ref, kind: :turn_ended}
      assert ActivityControl.finish(started, id, late) == started
      finished = ActivityControl.finish(started, id, %{fresh | kind: :turn_ended})
      assert is_nil(finished.speech_to_speech_capability.activity_turn)
    else
      assert active.participant_id == ctx.destination.participant_id
      assert is_nil(binding.activity_origin)
    end

    agent = current.speech_to_speech_capability.participant_id
    speak_to_destination(ctx, agent)
    send_caller_word(ctx, arm.active_epoch)
    caller = ctx.caller.participant_id

    assert_receive {:vxpipe_event,
                    %CallEngine.Event.ParticipantTranscription{
                      participant_id: ^caller,
                      final: true,
                      text: "HI"
                    }},
                   2_000

    assert_receive {:vxpipe_event, %CallEngine.Event.AgentSpeechStarted{participant_id: ^agent}},
                   3_000

    assert_receive {:test_audio_output, _,
                    %{audio_scope: :conversation, output_generation: generation}},
                   2_000

    assert generation > 0
  end

  defp activity_signal(origin) do
    %CallEngine.Provider.SpeechToText.Signal{
      kind: :turn_started,
      provider_sequence: 1,
      allocation_generation: origin.allocation_generation,
      turn_ref: make_ref(),
      audio_input_interval: origin.audio_input_interval,
      audio_output_interval: origin.audio_output_interval
    }
  end

  for timing <- [:retired, :awaiting_completion] do
    @tag :after_speech_transfer
    test "a recording change preserves ordinary calls with speech source #{timing}" do
      after_speech_transfer(unquote(timing), nil)
    end
  end

  for change <- [:attachment, :connection, :capability, :activation, :before_arm, :restart] do
    @tag :after_speech_transfer
    test "a retained microphone stays closed after a change of #{change}" do
      reject_replaced_microphone(unquote(change))
    end
  end

  defp reject_replaced_microphone(change) do
    ctx =
      verify_required_recognizer(true,
        privacy_participant?: true,
        media_policy: %{record_audio: true}
      )

    complete_agent_transfer(ctx)
    state = :sys.get_state(ctx.authority)
    privacy = Map.fetch!(ctx.plan.participants, "privacy")
    id = ctx.command.connection_id
    connection = state.connections[id]
    peer = connection.pid

    assert {:ok, _} =
             CallEngine.MediaPolicy.Authority.admit(
               state.media_policy_authority,
               privacy.participant_id
             )

    assert_receive {:test_sts_source_hold, ^peer, hold}, 1_000

    if change == :before_arm do
      :sys.replace_state(ctx.authority, &put_in(&1.connections[id].room_monitor, make_ref()))
      acknowledge_hold(peer, hold)
      assert %{phase: :failed} = :sys.get_state(ctx.authority).source_cutover
      refute_received {:test_sts_source_arm, ^peer, _}
    else
      acknowledge_hold(peer, hold)
      assert_receive {:test_sts_source_arm, ^peer, arm}, 2_000
      test_pid = self()

      :sys.replace_state(ctx.authority, fn current ->
        case change do
          :attachment ->
            put_in(current.connections[id].room_monitor, make_ref())

          :connection ->
            put_in(current.connections[id].pid, test_pid)

          :capability ->
            put_in(current.connections[id].speech_to_text.capability, test_pid)

          :activation ->
            put_in(current.text_capability.activation_id, "replacement")

          :restart ->
            current = put_in(current.connections[id].room_monitor, make_ref())
            put_in(current.source_cutover.restart_policy?, true)
        end
      end)

      :ok = TestTransferConnection.complete_source_arm(peer, {:ok, arm.active_epoch})
      assert %{phase: :failed} = :sys.get_state(ctx.authority).source_cutover
      refute_received {:test_sts_source_hold, ^peer, _}
    end

    assert :ok = CallEngine.Media.Ingress.confirm_source_hold(connection.speech_to_text.ingress)
  end

  for phase <- [:holding, :arming, :idle, :retiring, :rollback, :revised] do
    @tag :onward_transfer
    test "an onward transfer verifies the same controlled caller during #{phase}" do
      verify_onward_transfer(unquote(phase))
    end
  end

  for owner <- [:speech, :text] do
    @tag :retry_while_held
    test "a second failed transfer from #{owner} waits for the original recognizer replacement" do
      retry_while_held(unquote(owner), :early)
    end

    @tag :retry_while_held
    test "a late permission change fences the first arm after a retry from #{owner}" do
      retry_while_held(unquote(owner), :late)
    end
  end

  @tag :rollback_policy
  test "a recording change during rollback keeps the replacement recognizer" do
    ctx = retry_source(:text)
    id = ctx.command.connection_id
    task = transfer(ctx)
    assert_receive {:test_sts_source_hold, peer, hold}, 1_000
    acknowledge_hold(peer, hold)
    assert_receive {:test_sts_source_arm, ^peer, original}, 3_000
    assert {:error, :unavailable} = Task.await(task, 4_000)
    rolled_back = :sys.get_state(ctx.authority)
    assert is_nil(rolled_back.pending_participant_transfer)
    replacement = rolled_back.connections[id].speech_to_text

    assert {:ok, _} =
             CallEngine.MediaPolicy.Authority.admit(
               rolled_back.media_policy_authority,
               ctx.plan.participants["privacy"].participant_id
             )

    assert :sys.get_state(ctx.authority).source_cutover.restart_policy?
    :ok = TestTransferConnection.complete_source_arm(peer, {:ok, original.active_epoch})
    assert_receive {:test_sts_source_hold, ^peer, renewed}, 1_000
    acknowledge_hold(peer, renewed)
    assert_receive {:test_sts_source_arm, ^peer, refreshed}, 2_000
    refute refreshed.active_epoch == original.active_epoch
    :ok = TestTransferConnection.complete_source_arm(peer, {:ok, refreshed.active_epoch})
    latest = :sys.get_state(ctx.authority)
    assert is_nil(latest.source_cutover)
    assert latest.connections[id].speech_to_text.capability == replacement.capability
    assert latest.connections[id].speech_to_text.ingress == replacement.ingress
    assert :sys.get_state(replacement.ingress).source_epoch == refreshed.active_epoch
    send_caller_word(ctx, refreshed.active_epoch)
    assert_receive {:test_agent_runtime_stream, _, request}, 2_000
    assert List.last(request.messages).content =~ "HI"
  end

  @tag :rollback_policy
  test "an onward transfer waits for the microphone attachment without requesting recognition" do
    ctx = retry_source(:silent)
    id = ctx.command.connection_id
    privacy = Map.fetch!(ctx.plan.participants, "privacy")
    attach_privacy_monitor(ctx, privacy)
    original = :sys.get_state(ctx.authority).connections[id]
    reopen_caller(ctx, original.pid, original.speech_to_text.ingress)

    assert {:ok, %{demanded?: false, allocation_generation: nil}} =
             CallEngine.Capability.SpeechToText.input_binding(original.speech_to_text.capability)

    task = transfer(ctx)
    assert_receive {:test_sts_source_hold, peer, hold}, 1_000

    assert_receive {:vxpipe_transfer_progress, _, %{destination: "support", phase: :recovering}},
                   2_000

    :ok = :sys.suspend(ctx.authority)

    try do
      acknowledge_hold(peer, hold)
      :ok = :sys.suspend(peer)
    after
      :ok = :sys.resume(ctx.authority)
    end

    try do
      held = :sys.get_state(ctx.authority)
      assert held.source_cutover.phase == :held
      assert is_nil(held.connections[id].speech_to_text)
      refute_received {:test_sts_source_arm, ^peer, _}

      assert {:ok, %{source_hold: :pending}} =
               RoomAuthority.readiness_binding(ctx.authority, 1_000)
    after
      :ok = :sys.resume(peer)
    end

    assert_receive {:test_sts_source_arm, ^peer, arm}, 3_000
    assert {:error, :unavailable} = Task.await(task, 4_000)
    :ok = TestTransferConnection.complete_source_arm(peer, {:ok, arm.active_epoch})
    latest = :sys.get_state(ctx.authority)
    assert is_nil(latest.source_cutover)
    refute_received {:test_sts_source_arm, ^peer, _}
    replacement = latest.connections[id].speech_to_text
    refute replacement.capability == original.speech_to_text.capability
    assert :sys.get_state(replacement.ingress).source_epoch == arm.active_epoch

    assert {:ok, %{demanded?: false, allocation_generation: nil}} =
             CallEngine.Capability.SpeechToText.input_binding(replacement.capability)
  end

  defp retry_while_held(owner, order) do
    ctx = retry_source(owner)
    id = ctx.command.connection_id
    before = :sys.get_state(ctx.authority)
    peer = before.connections[id].pid
    initial = before.connections[id].speech_to_text

    :ok = GenServer.call(peer, :defer_readiness)
    task = transfer(ctx)
    assert_receive {:test_sts_source_hold, ^peer, hold}, 1_000
    receipt = acknowledge_hold(peer, hold)
    assert_receive {:test_transfer_readiness_waiting, ^peer}, 3_000
    installing = :sys.get_state(ctx.authority)
    replacement = installing.connections[id].speech_to_text
    refute replacement.capability == initial.capability

    deadline = installing.pending_participant_transfer.handoff.deadline_ms
    generation = await_replacement(replacement.capability, deadline)

    # Deliver a policy invalidation while the release graph is still being
    # verified. Its current generation must not be used to arm the source.
    :sys.replace_state(ctx.authority, fn state ->
      ^replacement = state.connections[id].speech_to_text
      RoomAuthority.STSSourceCutover.hold(state, :policy, generation)
    end)

    :ok = GenServer.call(peer, :complete_readiness)
    assert {:error, :unavailable} = Task.await(task, 4_000)
    held = :sys.get_state(ctx.authority)

    assert %{phase: :held, old_stt_generation: ^generation, stt_ready?: false} =
             held.source_cutover

    next = transfer(ctx)
    assert {:error, :unavailable} = Task.await(next, 4_000)
    retry = :sys.get_state(ctx.authority)

    assert %{phase: :held, old_stt_generation: ^generation, stt_ready?: false} =
             retry.source_cutover

    refute_received {:test_sts_source_hold, ^peer, _}
    refute_received {:test_sts_source_arm, ^peer, _}

    assert retry.connections[id].speech_to_text.capability == replacement.capability

    ingress = replacement.ingress
    notice = install_recording_policy(ctx, retry.media_policy_authority, ingress, order)
    assert_receive {:test_sts_source_arm, ^peer, arm}, 2_000
    assert arm.token == hold.token
    assert arm.receipt == receipt
    if order == :late, do: send(ctx.authority, notice)
    epoch = finish_retry_arm(ctx.authority, peer, ingress, arm, order)
    current = :sys.get_state(ctx.authority)
    assert is_nil(current.source_cutover)
    assert current.connections[id].speech_to_text.capability == replacement.capability
    assert current.connections[id].speech_to_text.ingress == ingress
    assert :sys.get_state(ingress).source_epoch == epoch
    send_caller_word(ctx, epoch)

    assert_receive {:vxpipe_event,
                    %CallEngine.Event.ParticipantTranscription{final: true, text: "HI"}},
                   2_000
  end

  # Both enforcers apply the policy before the room observes their messages.
  # Run the real ingress notice before the pending provider events, or deliver
  # it after the first arm. The enforcers may run in either order.
  defp install_recording_policy(ctx, policy, ingress, order) do
    observer = self()
    :sys.suspend(ctx.authority)
    :sys.replace_state(ingress, &%{&1 | origin_notifier: observer})

    try do
      privacy = ctx.plan.participants["privacy"].participant_id
      assert {:ok, _} = CallEngine.MediaPolicy.Authority.admit(policy, privacy)

      assert_receive {:vxpipe_stt_source_origin_invalidated, ^ingress, identity, origin, _,
                      previous} = notice

      if order == :early do
        :sys.replace_state(ctx.authority, fn state ->
          RoomAuthority.STSSourceCutover.origin_invalidated(
            state,
            ingress,
            identity,
            origin,
            previous
          )
        end)
      end

      notice
    after
      :sys.replace_state(ingress, &%{&1 | origin_notifier: ctx.authority})
      :sys.resume(ctx.authority)
    end
  end

  # An invalidation can reach the room after the replacement has connected.
  # Only that explicit revocation allows a second hold under a new token.
  defp finish_retry_arm(authority, peer, ingress, arm, order) do
    cutover = :sys.get_state(authority).source_cutover
    assert cutover.phase == :arming and cutover.active_epoch == arm.active_epoch
    assert cutover.restart_policy? == (order == :late)
    :ok = TestTransferConnection.complete_source_arm(peer, {:ok, arm.active_epoch})

    if cutover.restart_policy? do
      assert_receive {:test_sts_source_hold, ^peer, renewed}, 1_000
      refute renewed.token == arm.token
      assert :ok = CallEngine.Media.Ingress.confirm_source_hold(ingress)
      assert is_nil(:sys.get_state(ingress).source_epoch)
      receipt = acknowledge_hold(peer, renewed)
      assert_receive {:test_sts_source_arm, ^peer, refreshed}, 2_000
      assert refreshed.token == renewed.token
      assert refreshed.receipt == receipt
      refute refreshed.active_epoch == arm.active_epoch
      :ok = TestTransferConnection.complete_source_arm(peer, {:ok, refreshed.active_epoch})
      refreshed.active_epoch
    else
      arm.active_epoch
    end
  end

  defp await_replacement(capability, deadline) do
    assert System.monotonic_time(:millisecond) < deadline,
           "the replacement recognizer never connected"

    case CallEngine.Capability.SpeechToText.input_binding(capability) do
      {:ok, %{status: :ready, allocation_generation: generation}} when is_reference(generation) ->
        generation

      {:ok, %{status: :preparing}} ->
        receive do
        after
          5 -> await_replacement(capability, deadline)
        end
    end
  end

  defp retry_source(:speech) do
    morse_room(
      %{
        llm: %{provider: "fixture", model: "test:unavailable"},
        text_to_speech: %{provider: "morse_code", model: "morse"}
      },
      source_control?: true,
      transcript_policy: :selected,
      privacy_participant?: true,
      media_policy: %{record_audio: true}
    )
  end

  defp retry_source(mode) when mode in [:text, :silent] do
    restriction =
      if mode == :silent,
        do: %{record_audio: false, save_transcripts: false, transcript_routes: %{}},
        else: %{record_audio: false}

    ctx =
      verify_required_recognizer(true,
        onward?: true,
        rollback?: true,
        privacy_participant?: true,
        privacy_policy: restriction,
        media_policy: %{record_audio: true}
      )

    complete_agent_transfer(ctx)
    {agent, activation, owner} = RoomAuthority.active_participant(:sys.get_state(ctx.authority))

    %{
      ctx
      | agent: %{agent | activation_id: activation},
        capability: owner,
        destination: Map.fetch!(ctx.plan.participants, "support")
    }
    |> Map.merge(%{from_key: "billing", to_key: "support"})
  end

  defp attach_privacy_monitor(ctx, privacy) do
    assert {:ok, join} =
             CallEngine.Command.JoinParticipant.new(
               tenant_id: ctx.plan.tenant_id,
               actor_id: ctx.plan.actor_id,
               room_id: ctx.plan.room_id,
               participant_id: privacy.participant_id,
               role: :monitor,
               deadline: DateTime.add(DateTime.utc_now(), 5, :second)
             )

    assert {:ok, _} = CallEngine.join_participant(join)

    command = %{
      ctx.command
      | participant_id: privacy.participant_id,
        connection_id: "observer",
        deadline: DateTime.add(DateTime.utc_now(), 5, :second)
    }

    sink = start_supervised!({TestAudioOutputSink, observer: self()}, id: :privacy_sink)
    assert {:ok, _} = TestTransferConnection.attach(command, sink)
  end

  defp verify_onward_transfer(phase) do
    ctx =
      verify_required_recognizer(true,
        privacy_participant?: true,
        onward?: true,
        rollback?: phase == :rollback,
        media_policy: %{record_audio: true}
      )

    if phase != :retiring, do: complete_agent_transfer(ctx)
    state = :sys.get_state(ctx.authority)
    if phase != :retiring, do: assert(is_nil(state.speech_to_speech_runtime))
    id = ctx.command.connection_id
    peer = state.connections[id].pid
    privacy = Map.fetch!(ctx.plan.participants, "privacy")
    {source, activation, owner} = RoomAuthority.active_participant(state)
    assert source.participant_id == ctx.destination.participant_id

    prior =
      if phase != :idle do
        if phase == :revised do
          assert {:ok, _} =
                   CallEngine.MediaPolicy.Authority.admit(
                     state.media_policy_authority,
                     privacy.participant_id
                   )
        else
          attach_privacy_monitor(ctx, privacy)
        end

        assert_receive {:test_sts_source_hold, ^peer, hold}, 1_000

        if phase in [:arming, :revised] do
          acknowledge_hold(peer, hold)
          assert_receive {:test_sts_source_arm, ^peer, arm}, 2_000
          arm
        else
          hold
        end
      end

    task =
      transfer(
        %{
          ctx
          | agent: %{source | activation_id: activation},
            capability: owner,
            destination: Map.fetch!(ctx.plan.participants, "support")
        }
        |> Map.merge(%{from_key: "billing", to_key: "support"})
      )

    assert_receive {:vxpipe_transfer_progress, _, %{destination: "support", phase: :preparing}},
                   2_000

    if phase == :revised do
      assert {:ok, _} =
               CallEngine.MediaPolicy.Authority.leave(
                 state.media_policy_authority,
                 privacy.participant_id
               )

      assert :sys.get_state(ctx.authority).source_cutover.restart_policy?
    end

    if phase in [:arming, :revised],
      do: :ok = TestTransferConnection.complete_source_arm(peer, {:ok, prior.active_epoch})

    hold =
      if phase in [:holding, :retiring, :rollback] do
        prior
      else
        assert_receive {:test_sts_source_hold, ^peer, next}, 2_000
        next
      end

    acknowledge_hold(peer, hold)
    assert_receive {:test_sts_source_arm, ^peer, arm}, 3_000
    refute_received {:vxpipe_transfer_progress, _, %{destination: "support", phase: :completed}}
    :ok = TestTransferConnection.complete_source_arm(peer, {:ok, arm.active_epoch})

    expected =
      if phase == :rollback do
        assert {:error, :unavailable} = Task.await(task, 4_000)
        source.participant_id
      else
        assert {:ok, %{"destination" => "support"}} = Task.await(task, 4_000)
        ctx.plan.participants["support"].participant_id
      end

    current = :sys.get_state(ctx.authority)
    assert current.text_capability.participant_id == expected

    if phase == :rollback do
      assert {^source, ^activation, ^owner} = RoomAuthority.active_participant(current)
    end

    refute CallEngine.MediaPolicy.Authority.snapshot(current.media_policy_authority).effective.record_audio
    if phase == :retiring, do: assert_retained_tool(ctx, current)

    assert is_nil(current.source_cutover)

    assert :sys.get_state(current.connections[id].speech_to_text.ingress).source_epoch ==
             arm.active_epoch

    send_caller_word(ctx, arm.active_epoch)
    assert_receive {:test_agent_runtime_stream, _, request}, 2000
    assert List.last(request.messages).content =~ "HI"
  end

  defp after_speech_transfer(timing, mode) do
    ctx =
      verify_required_recognizer(true,
        turn_control: mode,
        privacy_participant?: true,
        media_policy: %{record_audio: true}
      )

    if timing == :retired, do: complete_agent_transfer(ctx)
    state = :sys.get_state(ctx.authority)

    if timing == :retired do
      assert is_nil(state.speech_to_speech_runtime)
    else
      assert_retained_tool(ctx, state)
    end

    privacy = Map.fetch!(ctx.plan.participants, "privacy")
    input = state.connections[ctx.command.connection_id].speech_to_text
    initial = :sys.get_state(input.ingress).source_epoch
    assert is_reference(initial)

    assert {:ok, next} =
             CallEngine.MediaPolicy.Authority.admit(
               state.media_policy_authority,
               privacy.participant_id
             )

    refute next.effective.record_audio
    peer = state.connections[ctx.command.connection_id].pid
    epoch = reopen_caller(ctx, peer, input.ingress)
    refute epoch == initial

    if timing == :awaiting_completion do
      held = :sys.get_state(ctx.authority)
      assert_retained_tool(ctx, held)
      complete_agent_transfer(ctx)
      assert is_nil(:sys.get_state(ctx.authority).speech_to_speech_runtime)
    end

    assert {:ok, _} =
             CallEngine.MediaPolicy.Authority.leave(
               state.media_policy_authority,
               privacy.participant_id
             )

    active = reopen_caller(ctx, peer, input.ingress)
    refute active == epoch
    send_caller_word(ctx, active)
    assert_receive {:test_agent_runtime_stream, _, request}, 2000
    assert List.last(request.messages).content =~ "HI"
  end

  defp send_caller_word(ctx, epoch) do
    attachment = TestTransferConnection.attachment(ctx.command)

    # A frame stamped in the same millisecond as release is pre-cutover.
    released_at = System.monotonic_time(:millisecond)
    timer = :erlang.start_timer(1, self(), :sample_caller)
    assert_receive {:timeout, ^timer, :sample_caller}, 1_000
    assert System.monotonic_time(:millisecond) > released_at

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

  defp reopen_caller(ctx, peer, ingress) do
    assert_receive {:test_sts_source_hold, ^peer, hold}, 1_000
    acknowledge_hold(peer, hold)
    assert_receive {:test_sts_source_arm, ^peer, arm}, 2_000
    :ok = TestTransferConnection.complete_source_arm(peer, {:ok, arm.active_epoch})
    assert is_nil(:sys.get_state(ctx.authority).source_cutover)
    assert :sys.get_state(ingress).opening_input_admission == :open
    assert :sys.get_state(ingress).source_epoch == arm.active_epoch
    arm.active_epoch
  end

  defp verify_required_recognizer(observed?, options \\ []) do
    {connect?, options} = Keyword.pop(options, :connect_during_read?, false)

    ctx =
      morse_room(
        %{
          llm: %{provider: "fixture", model: "test:scripted"},
          text_to_speech: %{provider: "morse_code", model: "morse"}
        },
        [source_control?: true, transcript_policy: :selected] ++ options
      )

    initial = :sys.get_state(ctx.authority).connections[ctx.command.connection_id].speech_to_text

    assert {:ok, %{reporting: :required}} =
             CallEngine.Capability.SpeechToText.input_binding(initial.capability)

    peer = :sys.get_state(ctx.authority).connections[ctx.command.connection_id].pid
    unless observed?, do: :ok = GenServer.call(peer, :defer_readiness)
    if connect?, do: :ok = GenServer.call(peer, {:observe_speech_preparation, self()})
    task = transfer(ctx)
    assert_receive {:test_sts_source_hold, ^peer, hold}, 1_000
    acknowledge_hold(peer, hold)

    if connect?, do: connect_during_transfer(ctx.authority, peer)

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
    ctx
  end

  defp connect_during_transfer(authority, peer) do
    assert_receive {:test_speech_preparing, reader, ingress, provider, scope}, 2_000
    assert %{owner: _, attempt_id: _, generation: _, deadline_ms: _} = scope
    capability = provider.instance
    generation = await_replacement(capability, scope.deadline_ms)
    assert {:ok, binding} = CallEngine.Capability.SpeechToText.input_binding(capability, provider)
    assert is_binary(provider.binding)
    assert %{phase: :held, token: hold} = :sys.get_state(authority).source_cutover

    # Replay the first generation notification between the ingress reads.
    :ok = :sys.suspend(capability)
    :erlang.trace(capability, true, [:receive])

    try do
      _ = :sys.replace_state(ingress, &%{&1 | native_generation: nil})
      send(reader, :continue_speech_preparation)

      assert_receive {:trace, ^capability, :receive,
                      {:"$gen_call", {^reader, _}, {:input_binding, ^provider}}},
                     1_000

      assert :ok =
               CallEngine.Media.Ingress.bind_native_generation(
                 ingress,
                 generation,
                 binding.source_intervals
               )
    after
      :erlang.trace(capability, false, [:receive])
      :sys.resume(capability)
    end

    assert_receive {:test_speech_preparing, next, ^ingress, ^provider, ^scope}, 2_000
    assert %{phase: :held, token: ^hold} = :sys.get_state(authority).source_cutover
    :ok = GenServer.call(peer, {:observe_speech_preparation, nil})
    refute_received {:test_sts_source_arm, ^peer, _}
    send(next, :continue_speech_preparation)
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
    receipt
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
    prefix =
      cond do
        origin == :caller -> "caller-transfer"
        Map.has_key?(context, :to_key) -> "onward-transfer"
        true -> "sts-transfer"
      end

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
