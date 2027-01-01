defmodule Vxpipe.CallEngine.TestPlayedSpeechRoom do
  @moduledoc "Private compiled speech fixtures with a separately credentialed finite recognizer."
  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [start_supervised!: 1]
  alias Vxpipe.CallEngine
  alias Vxpipe.CallEngine.ParticipantSupervisor
  alias Vxpipe.CallEngine.{CallInvocation, Flow, FlowCompiler, ParticipantCapabilitySupervisor}
  alias Vxpipe.CallEngine.{TestAudioOutputSink, TestCallStartup, TestTenantCredentialSource}

  @agent_stt %{
    provider: "google",
    model: "test-buffered",
    credential_name: "output",
    languages: ["en"]
  }
  @tenant "tenant-played-speech"

  def begin_transfer(ctx, digit \\ "6") do
    assert {:ok, :started} =
             CallEngine.keypad_input(
               @tenant,
               ctx.plan.room_id,
               ctx.opened.incarnation_id,
               ctx.command.participant_id,
               digit,
               %{source: :media_stream, event_id: "agent-output:#{digit}"}
             )

    assert_receive {:tenant_credential_resolver_waiting, resolver}, 2_000
    attempt = :sys.get_state(ctx.authority).pending_participant_transfer.attempt_id
    send(resolver, :resolve)
    TestCallStartup.install_sts_fixture(ctx.authority, wire_options: [observer: self()])
    assert_receive {:alternate_setup, provider, wire, _}, 2_000
    {provider, wire, attempt}
  end

  def agent_hangup(ctx) do
    state = :sys.get_state(ctx.authority)
    command = state.speech_reply.command

    context = %{
      hangup_context(ctx, :caller)
      | attachment: command.attachment,
        activation_id: state.text_capability.activation_id,
        command_id: command.id,
        correlation_id: command.correlation_id
    }

    {:vxpipe_platform_effect, GenServer.whereis(state.text_capability.pid), context, :hangup}
  end

  def hangup_context(ctx, origin) do
    human = ctx.command.participant_id

    %CallEngine.Tool.Context{
      tenant_id: ctx.plan.tenant_id,
      room_id: ctx.plan.room_id,
      incarnation_id: ctx.opened.incarnation_id,
      agent_participant_id: ctx.agent.participant_id,
      source_participant_id: human,
      connection_id: ctx.command.connection_id,
      command_id: "hangup",
      correlation_id: "tool",
      request_origin: origin
    }
  end

  def hangup(ctx) do
    state = :sys.get_state(ctx.authority)
    source = state.speech_to_speech_capability
    snapshot = CallEngine.MediaPolicy.Authority.snapshot(state.media_policy_authority)
    human = ctx.command.participant_id

    evidence = %{
      identity: source.input_handle.identity,
      epoch: source.input_epoch,
      audio_interval: CallEngine.MediaPolicy.Snapshot.interval(snapshot, :audio_input, human)
    }

    context = hangup_context(ctx, :sts)
    scope = %{source: source, evidence: evidence, context: context}

    assert CallEngine.RoomAuthority.SpeechToSpeech.Tools.platform_effect_current?(
             state,
             ctx.capability,
             scope
           )

    send(ctx.authority, {:vxpipe_sts_platform_effect, ctx.capability, scope, :hangup})
    :sys.get_state(ctx.authority).sts_hangup.timer
  end

  def answer_and_play(ctx), do: play_queued(ctx, queue_reply(ctx))

  def queue_reply(ctx) do
    ask(ctx, 0, "Say hello?")
    assert_receive {:test_agent_runtime_stream, model, _}, 2_000
    reply(ctx, model)
  end

  def reply(ctx, model) do
    CallEngine.TestFishLiveRoom.answer(model, "Hello world.")
    provider = ctx.provider
    assert_receive {:alternate_reply, ^provider, origin, {:speak, reply, "Hello world."}}, 2_000
    assert_receive {:alternate_reply, ^provider, _, {:finish, ^reply}}, 2_000
    {reply, origin}
  end

  def play_queued(ctx, {reply, origin}) do
    provider = ctx.provider

    assert :ok =
             GenServer.call(
               provider,
               {:emit, :response_started,
                [turn_ref: reply, response_index: 1, response_context: origin]}
             )

    assert_receive {:sts_output_permitted, ^provider, _, ^reply, output}, 1_000
    assert {:ok, _} = GenServer.call(provider, {:output, output, :binary.copy(<<5, 2>>, 480)})
    assert_receive {:test_audio_output, _, _}, 1_000
    assert_receive {:vxpipe_speech_credit, _, ^output, _, :ok}, 1_000

    assert :ok =
             GenServer.call(
               provider,
               {:emit, :output_completed, [turn_ref: reply, request_ref: output]}
             )

    assert_receive {:test_audio_output_finish, _, _}, 1_000
    assert :ok = TestAudioOutputSink.playback_progress(ctx.sink, 20, 20)
    assert :ok = TestAudioOutputSink.playback_completed(ctx.sink)

    if :sys.get_state(ctx.capability).clip_jobs do
      assert_receive {:allocated, stt, _}, 1_000
      stt
    end
  end

  def complete(provider, text) do
    monitor = Process.monitor(provider)
    assert_receive {:clip_command, ^provider, {:audio, _}, from}, 1_000
    GenServer.reply(from, :ok)
    assert_receive {:clip_command, ^provider, :finish, final}, 1_000
    finish_clip(provider, final, text)
    assert_receive {:DOWN, ^monitor, :process, ^provider, _}, 1_000
  end

  def finish_clip(provider, final, text) do
    fields = [turn_ref: make_ref(), text: text, endpointing: :provider_semantic]
    assert :ok = GenServer.call(provider, {:emit, :turn_ended, fields})
    assert :ok = GenServer.call(provider, {:emit, :input_finished, []})
    GenServer.reply(final, :ok)
  end

  def speak(%{provider: provider, sink: sink} = ctx, sequence \\ 0) do
    {turn, output} = start_speech(ctx, sequence, 480)
    sink_turn = :sys.get_state(ctx.capability).active_output.sink_turn

    assert :ok =
             GenServer.call(
               provider,
               {:emit, :output_completed, [turn_ref: turn, request_ref: output]}
             )

    assert_receive {:test_audio_output_finish, ^sink, ^sink_turn}, 1_000
    assert :ok = TestAudioOutputSink.playback_progress(sink, 20, 20)
    assert :ok = TestAudioOutputSink.playback_completed(sink)
    {turn, output}
  end

  def push_frame(%{command: command} = ctx, sequence, pcm) do
    frame = %CallEngine.Media.AudioFrame{
      tenant_id: command.tenant_id,
      room_id: command.room_id,
      incarnation_id: command.incarnation_id,
      participant_id: command.participant_id,
      connection_id: command.connection_id,
      track_id: "microphone",
      codec: :linear16,
      sample_rate: 16_000,
      channels: 1,
      sequence_number: sequence,
      timestamp: sequence * 320,
      payload: :binary.copy(<<13, 0>>, 320),
      received_at: System.monotonic_time(:millisecond)
    }

    assert :ok =
             CallEngine.TestTransferConnection.run(command, fn ->
               CallEngine.push_speech_to_speech_audio(ctx.attachment, frame)
             end)

    if pcm do
      assert :ok =
               CallEngine.TestTransferConnection.run(command, fn ->
                 CallEngine.push_audio(ctx.attachment, %{frame | payload: pcm})
               end)
    end
  end

  def ask(%{provider: provider} = ctx, sequence, text) do
    push_frame(ctx, sequence, nil)
    assert_receive {:alternate_input, ^provider, context, _pcm}, 1_000
    turn = make_ref()
    assert :ok = GenServer.call(provider, {:emit, :speech_started, [turn_ref: turn]})

    assert :ok =
             GenServer.call(
               provider,
               {:emit, :turn_ended, [turn_ref: turn, text: text, endpointing: :provider_semantic]}
             )

    {turn, context}
  end

  def start_speech(ctx, sequence, samples) do
    {turn, output, _frame} = start_speech_frame(ctx, sequence, :binary.copy(<<1, 0>>, samples))
    {turn, output}
  end

  def start_speech_frame(%{provider: provider, sink: sink} = ctx, sequence, pcm) do
    {turn, context} = ask(ctx, sequence, "QUESTION")

    assert :ok =
             GenServer.call(
               provider,
               {:emit, :response_started,
                [turn_ref: turn, response_index: sequence + 1, response_context: context]}
             )

    assert_receive {:sts_output_permitted, ^provider, _, ^turn, output}, 1_000
    assert {:ok, _} = GenServer.call(provider, {:output, output, pcm})
    assert_receive {:test_audio_output, ^sink, %{source_frame: {^output, _}} = frame}, 1_000
    assert_receive {:vxpipe_speech_credit, _, ^output, _, :ok}
    {turn, output, frame}
  end

  def room(mode \\ :provider, media_policy \\ %{}, before_ready \\ fn _, accept -> accept.() end) do
    input = %{
      media_policy: media_policy,
      schema_version: Flow.schema_version(),
      incoming_call: %{caller: "caller", handled_by: "assistant"},
      defaults: %{
        model_type: "speech_to_speech",
        capabilities: %{speech_to_speech: %{provider: "google", model: "test-input-only"}}
      },
      participants: %{
        "caller" => %{
          type: "human",
          connection: %{service: "web", mode: "receive", admission: "start_call"}
        },
        "assistant" => %{
          type: "agent",
          prompt: "Help.",
          first_message: %{mode: "wait_for_input"},
          capabilities: %{speech_to_text: @agent_stt}
        }
      }
    }

    input =
      if mode in [:agent, :tool, :agent_disabled, :agent_streaming] do
        put_in(input, [:defaults, :capabilities], %{
          llm: %{provider: "fixture", model: "echo"},
          speech_to_speech: %{provider: "google", model: "test-assisted-input"}
        })
      else
        input
      end

    input =
      if mode == :transfer do
        original = input.participants["assistant"]

        source =
          Map.merge(original, %{
            transfers: ["billing"],
            keypad_actions: %{"caller" => %{"6" => %{type: "transfer", participant: "billing"}}}
          })

        billing =
          Map.merge(original, %{
            prompt: "Billing.",
            transfers: ["assistant"],
            keypad_actions: %{"caller" => %{"7" => %{type: "transfer", participant: "assistant"}}}
          })

        input
        |> Map.put(:wait_sounds, %{call_setup: nil, transfer_to_agent: nil, transfer_joining: nil})
        |> put_in([:participants, "assistant"], source)
        |> put_in([:participants, "billing"], billing)
      else
        input
      end

    input =
      if mode == :tool do
        put_in(input, [:participants, "assistant", :tools], %{
          "submitted_host_tool" => %{
            type: "host",
            tool: "submitted_host_tool",
            conversation_mode: "blocking"
          }
        })
      else
        input
      end

    input =
      if mode in [:hydra, :hydra_mistral, :hydra_mistral_31] do
        put_in(input, [:defaults, :capabilities], %{
          speech_to_speech: %{
            provider: "smallest_ai",
            model: "hydra-v1.1",
            options: %{"voice" => "zoe"}
          },
          speech_to_text: %{provider: "morse_code", model: "morse"}
        })
      else
        input
      end

    input =
      if mode in [:streaming, :hydra, :agent_streaming],
        do:
          put_in(
            input,
            [:participants, "assistant", :capabilities, :speech_to_text, :model],
            "test-streamed"
          ),
        else: input

    input =
      if mode in [:disabled, :agent_disabled],
        do: put_in(input, [:participants, "assistant", :capabilities], %{}),
        else: input

    input =
      if mode in [:hydra_mistral, :hydra_mistral_31] do
        selection = %{
          @agent_stt
          | provider: "mistral",
            model:
              if(mode == :hydra_mistral_31,
                do: "voxtral-mini-transcribe-realtime-3-1",
                else: "voxtral-mini-transcribe-realtime-3-0"
              )
        }

        put_in(input, [:participants, "assistant", :capabilities, :speech_to_text], selection)
      else
        input
      end

    assert {:ok, flow} = Flow.new(input, resource_id: "flow", revision: 1)

    assert {:ok, invocation} =
             CallInvocation.new(%{flow: %{id: "flow", revision: 1}, transport: %{type: "web"}},
               tenant_id: @tenant,
               actor_id: "actor"
             )

    assert {:ok, plan} =
             FlowCompiler.compile(
               flow,
               invocation,
               %{host_tools: %{"submitted_host_tool" => CallEngine.TestSubmittedHostTool}},
               transcript_policy: :selected
             )

    agent = plan.participants["assistant"]
    sink = start_supervised!({TestAudioOutputSink, observer: self()})

    credentials = %{
      {@tenant, "smallest_ai", "default"} => %{"api_key" => "local-hydra-test"},
      {@tenant, "google", "default"} => %{"api_key" => "guest-key"},
      {@tenant, "mistral", "output"} => %{"api_key" => "local-mistral-test"},
      {@tenant, "google", "output"} => %{"api_key" => "test-transcription"}
    }

    assert {:ok, opened} =
             TestCallStartup.start_call(plan,
               archive: [
                 enabled: true,
                 writer: {CallEngine.TestCollectingArchiveWriter, self()},
                 maximum_pending_facts: 128,
                 retry_delay_ms: 5,
                 drain_timeout_ms: 1_000
               ],
               credential_source: {TestTenantCredentialSource, {:await, self(), credentials}}
             )

    [{authority, _}] = Registry.lookup(CallEngine.RoomRegistry, {plan.tenant_id, plan.room_id})
    track = %{track_id: "microphone", codec: :linear16, sample_rate: 16_000, channels: 1}

    assert {:ok, command} =
             CallEngine.Command.AttachConnection.new(
               tenant_id: plan.tenant_id,
               actor_id: plan.actor_id,
               room_id: plan.room_id,
               incarnation_id: opened.incarnation_id,
               participant_id: plan.participants["caller"].participant_id,
               connection_id: "test-#{System.unique_integer([:positive])}",
               deadline: DateTime.add(DateTime.utc_now(), 5, :second)
             )

    assert {:ok, attachment} =
             CallEngine.TestTransferConnection.attach(command, sink, input_track: track)

    unless mode in [:disabled, :agent_disabled] do
      assert_receive {:tenant_credential_resolver_waiting, resolver}, 2_000
      send(resolver, :resolve)
    end

    {provider, accept} =
      if mode in [:hydra, :hydra_mistral, :hydra_mistral_31] do
        TestCallStartup.install_sts_fixture(authority,
          wire_module: CallEngine.TestHydraWire,
          wire_options: [observer: self()]
        )

        assert_receive {:hydra_wire, wire}, 2_000
        CallEngine.TestHydraWire.deliver(wire, %{type: "session.created"})

        assert_receive {:hydra_sent, ^wire,
                        %{"type" => "session.configure", "session" => settings}},
                       2_000

        {wire,
         fn ->
           CallEngine.TestHydraWire.deliver(wire, %{type: "session.configured", session: settings})
         end}
      else
        TestCallStartup.install_sts_fixture(authority, wire_options: [observer: self()])
        assert_receive {:alternate_setup, provider, wire, _}, 2_000
        {provider, fn -> send(provider, {:accepted, wire}) end}
      end

    capability =
      ParticipantCapabilitySupervisor.whereis_speech_to_speech(
        plan.tenant_id,
        plan.room_id,
        agent.participant_id
      )

    # Setup may precede parent registration. Wait for the supervisor to finish starting the tree.
    assert {:ok, participant, _} =
             ParticipantSupervisor.lookup(plan.tenant_id, plan.room_id, agent.participant_id)

    _ = DynamicSupervisor.count_children(ParticipantSupervisor.capabilities(participant))

    before_ready.(capability, accept)
    TestCallStartup.await_ready(plan.room_id, sink)
    TestCallStartup.await_open(plan)

    %{
      plan: plan,
      authority: authority,
      provider: provider,
      capability: capability,
      sink: sink,
      agent: agent,
      command: command,
      attachment: attachment,
      opened: opened
    }
  end
end
