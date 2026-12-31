defmodule Vxpipe.CallEngine.RoomAuthority.PlayedSpeechHangupTest do
  use ExUnit.Case, async: false
  @moduletag :capture_log

  alias Vxpipe.CallEngine.TestPlayedSpeechRoom, as: PlayedRoom
  alias Vxpipe.CallEngine
  alias Vxpipe.CallEngine.TestAudioOutputSink
  alias Vxpipe.CallEngine.Event.AgentSpeechStarted
  alias Vxpipe.CallEngine.Event.AgentTurnCompleted
  alias Vxpipe.CallEngine.Event.TextOutput

  setup do
    CallEngine.TestFishLiveRoom.install_model()
  end

  test "a native hangup waits for the current farewell even after audio retirement" do
    ctx = PlayedRoom.room()
    monitor = Process.monitor(ctx.authority)
    PlayedRoom.speak(ctx)
    assert_receive {:allocated, provider, _}, 1_000
    timer = PlayedRoom.hangup(ctx)
    assert Process.read_timer(timer) in 1..5_000
    PlayedRoom.complete(provider, "Goodbye.")
    assert_receive {:vxpipe_event, %TextOutput{text: "Goodbye."}}, 1_000
    assert_receive {:DOWN, ^monitor, :process, _, {:shutdown, :agent_hangup}}, 1_000
  end

  test "the existing hangup deadline survives handoff from active audio to the pending clip" do
    ctx = PlayedRoom.room()
    monitor = Process.monitor(ctx.authority)
    {turn, output} = PlayedRoom.start_speech(ctx, 0, 480)
    assert_receive {:vxpipe_event, %AgentSpeechStarted{}}, 1_000
    timer = PlayedRoom.hangup(ctx)

    assert :ok =
             GenServer.call(
               ctx.provider,
               {:emit, :output_completed, [turn_ref: turn, request_ref: output]}
             )

    assert_receive {:test_audio_output_finish, _, _}, 1_000
    assert :ok = TestAudioOutputSink.playback_progress(ctx.sink, 20, 20)
    assert :ok = TestAudioOutputSink.playback_completed(ctx.sink)
    assert_receive {:allocated, provider, _}, 1_000
    worker = Process.monitor(provider)
    assert_receive {:vxpipe_event, %AgentTurnCompleted{}}, 1_000
    assert :sys.get_state(ctx.authority).sts_hangup.timer == timer
    send(ctx.authority, {:timeout, timer, :sts_hangup})
    assert_receive {:DOWN, ^monitor, :process, _, {:shutdown, :agent_hangup}}, 1_000
    assert_receive {:DOWN, ^worker, :process, ^provider, _}, 1_000
    assert_receive {:test_archive_fact, %{kind: :agent_transcript_unavailable}}, 1_000
    refute_received {:vxpipe_event, %TextOutput{}}
  end

  test "a hangup admitted for an earlier farewell cannot terminate the replacement reply" do
    ctx = PlayedRoom.room(:agent)
    provider = PlayedRoom.answer_and_play(ctx)
    monitor = Process.monitor(ctx.authority)
    send(ctx.authority, PlayedRoom.agent_hangup(ctx))
    assert is_reference(:sys.get_state(ctx.authority).sts_hangup.timer)
    PlayedRoom.ask(ctx, 1, "Wait, can you repeat that?")

    assert_receive {:vxpipe_event,
                    %CallEngine.Event.ParticipantTranscription{
                      text: "Wait, can you repeat that?",
                      final: true
                    }},
                   1_000

    assert [{_, _}] = :sys.get_state(ctx.authority).speech_reply.pending
    PlayedRoom.complete(provider, "First reply.")
    assert_receive {:test_agent_runtime_stream, _, request}, 2_000
    assert List.last(request.messages).content =~ "repeat that?"
    assert is_nil(:sys.get_state(ctx.authority).sts_hangup)
    refute_received {:DOWN, ^monitor, :process, _, _}
  end

  test "a cancelled recognition releases a waiting question without invented history" do
    ctx = PlayedRoom.room(:agent)
    provider = PlayedRoom.answer_and_play(ctx)
    assert_receive {:clip_command, ^provider, {:audio, _}, from}, 1_000
    [clip] = :sys.get_state(ctx.authority).agent_clips
    PlayedRoom.ask(ctx, 1, "Then what?")
    _ = :sys.get_state(ctx.capability)

    send(
      ctx.authority,
      {:vxpipe_sts_clip_result, ctx.capability, clip.grant.ref, {:error, :cancelled}}
    )

    assert [%{status: {:error, :cancelled}}] = :sys.get_state(ctx.authority).agent_clips
    GenServer.reply(from, :ok)
    assert_receive {:test_archive_fact, %{kind: :agent_transcript_unavailable}}, 1_000
    assert_receive {:test_agent_runtime_stream, _, request}, 2_000
    assert List.last(request.messages).content =~ "Then what?"
    refute Enum.any?(request.messages, &(&1.role == :assistant and &1.content == "Hello world."))
    send(ctx.authority, {:vxpipe_sts_clip_released, clip.permit.key})
    assert :sys.get_state(ctx.authority).agent_clips == []
  end

  test "a tool-only hangup after input dispatch does not need a spoken reply" do
    ctx = PlayedRoom.room(:agent)
    monitor = Process.monitor(ctx.authority)
    PlayedRoom.ask(ctx, 0, "Please end this call.")
    assert_receive {:test_agent_runtime_stream, _, _}, 2_000
    state = :sys.get_state(ctx.authority)
    assert is_nil(state.speech_reply.command)
    [{{connection, correlation, id}, _}] = Map.to_list(state.agent_turns)

    context = %{
      PlayedRoom.hangup_context(ctx, :caller)
      | attachment: Map.fetch!(state.connections, connection).attachment,
        activation_id: state.text_capability.activation_id,
        command_id: id,
        correlation_id: correlation
    }

    send(
      ctx.authority,
      {:vxpipe_platform_effect, GenServer.whereis(state.text_capability.pid), context, :hangup}
    )

    assert_receive {:DOWN, ^monitor, :process, _, {:shutdown, :agent_hangup}}, 1_000
    refute_received {:allocated, _, _}
  end

  test "a waiting LLM goodbye keeps its first deadline from submission to spoken history" do
    ctx = PlayedRoom.room(:agent)
    monitor = Process.monitor(ctx.authority)
    queued = PlayedRoom.queue_reply(ctx)
    assert :sys.get_state(ctx.authority).sts_turns == %{}
    send(ctx.authority, PlayedRoom.agent_hangup(ctx))
    timer = :sys.get_state(ctx.authority).sts_hangup.timer
    assert Process.read_timer(timer) in 1..5_000
    provider = PlayedRoom.play_queued(ctx, queued)
    assert :sys.get_state(ctx.authority).sts_hangup.timer == timer
    PlayedRoom.complete(provider, "Hello, world!")
    assert_receive {:vxpipe_event, %TextOutput{text: "Hello, world!"}}, 1_000
    assert_receive {:DOWN, ^monitor, :process, _, {:shutdown, :agent_hangup}}, 1_000
  end

  test "an old activation or command cannot end a newer reply" do
    ctx = PlayedRoom.room(:agent)
    provider = PlayedRoom.answer_and_play(ctx)
    {:vxpipe_platform_effect, pid, context, :hangup} = PlayedRoom.agent_hangup(ctx)

    for outdated <- [
          %{context | activation_id: make_ref()},
          %{context | command_id: "stale"},
          %{context | correlation_id: "other"},
          %{context | attachment: make_ref()}
        ] do
      send(ctx.authority, {:vxpipe_platform_effect, pid, outdated, :hangup})
      assert is_nil(:sys.get_state(ctx.authority).sts_hangup)
    end

    PlayedRoom.complete(provider, "Still here.")
    assert_receive {:vxpipe_event, %TextOutput{text: "Still here."}}, 1_000
  end

  test "a delayed tool result cannot acquire an input epoch that changed before delivery" do
    ctx = PlayedRoom.room(:agent)
    _provider = PlayedRoom.answer_and_play(ctx)
    effect = PlayedRoom.agent_hangup(ctx)

    :sys.replace_state(ctx.authority, fn room ->
      put_in(room.speech_to_speech_capability.input_epoch, make_ref())
    end)

    send(ctx.authority, effect)
    assert is_nil(:sys.get_state(ctx.authority).sts_hangup)
  end

  test "an LLM tool waits for the played goodbye once and keeps its first deadline" do
    ctx = PlayedRoom.room(:agent)
    monitor = Process.monitor(ctx.authority)
    provider = PlayedRoom.answer_and_play(ctx)
    effect = PlayedRoom.agent_hangup(ctx)
    send(ctx.authority, effect)
    timer = :sys.get_state(ctx.authority).sts_hangup.timer
    assert Process.read_timer(timer) in 1..5_000
    send(ctx.authority, effect)
    assert :sys.get_state(ctx.authority).sts_hangup.timer == timer
    PlayedRoom.complete(provider, "Hello, world!")
    assert_receive {:vxpipe_event, %TextOutput{text: "Hello, world!"}}, 1_000
    assert_receive {:DOWN, ^monitor, :process, _, {:shutdown, :agent_hangup}}, 1_000
  end

  for audio <- [false, true] do
    test "a typed request can hang up with audio response set to #{audio}" do
      ctx = PlayedRoom.room(:agent)

      {:ok, command} =
        CallEngine.Command.SendText.new(
          tenant_id: ctx.plan.tenant_id,
          actor_id: ctx.plan.actor_id,
          room_id: ctx.plan.room_id,
          incarnation_id: ctx.opened.incarnation_id,
          participant_id: ctx.command.participant_id,
          connection_id: ctx.command.connection_id,
          correlation_id: "typed",
          content: "Goodbye.",
          run_immediately: true,
          audio_response: unquote(audio),
          deadline: DateTime.add(DateTime.utc_now(), 5, :second)
        )

      assert :ok = CallEngine.TestTransferConnection.send_text(command)
      assert_receive {:test_agent_runtime_stream, model, _}, 2_000

      pending =
        if unquote(audio) do
          PlayedRoom.play_queued(ctx, PlayedRoom.reply(ctx, model))
        end

      monitor = Process.monitor(ctx.authority)
      state = :sys.get_state(ctx.authority)

      context = %{
        PlayedRoom.hangup_context(ctx, :caller)
        | attachment: Map.fetch!(state.connections, command.connection_id).attachment,
          activation_id: state.text_capability.activation_id,
          command_id: command.id,
          correlation_id: command.correlation_id,
          audio_response: unquote(audio)
      }

      send(
        ctx.authority,
        {:vxpipe_platform_effect, GenServer.whereis(state.text_capability.pid), context, :hangup}
      )

      if pending do
        assert is_reference(:sys.get_state(ctx.authority).sts_hangup.timer)
        PlayedRoom.complete(pending, "Hello, world!")
        assert_receive {:vxpipe_event, %TextOutput{text: "Hello, world!"}}, 1_000
      end

      assert_receive {:DOWN, ^monitor, :process, _, {:shutdown, :agent_hangup}}, 1_000
    end
  end

  test "a tool completion can finish its own farewell under the original caller grant" do
    Application.put_env(:vxpipe_call_engine, :submitted_host_tool_observer, self())
    on_exit(fn -> Application.delete_env(:vxpipe_call_engine, :submitted_host_tool_observer) end)
    ctx = PlayedRoom.room(:tool)
    monitor = Process.monitor(ctx.authority)
    PlayedRoom.ask(ctx, 0, "Please check and hang up.")
    assert_receive {:test_agent_runtime_stream, model, input}, 2_000
    assert Enum.any?(input.tools, &(&1.name == "submitted_host_tool"))
    state = :sys.get_state(ctx.authority)
    attachment = Map.fetch!(state.connections, ctx.command.connection_id).attachment
    activation = state.text_capability.activation_id
    coordinator = GenServer.whereis(state.text_capability.pid)

    {:ok, operation} =
      Vxpipe.AgentRuntime.ToolCall.new(
        id: "lookup",
        name: "submitted_host_tool",
        arguments: %{"value" => "verified"}
      )

    {:ok, response} = Vxpipe.AgentRuntime.ModelResponse.new(text: "", tool_calls: [operation])
    send(model, {:test_agent_runtime_response, {:ok, response}})
    assert_receive {:submitted_host_tool_started, execution, "verified"}, 2_000
    send(execution, :release_submitted_host_tool)
    assert_receive {:test_agent_runtime_stream, continuation, _}, 2_000
    provider = PlayedRoom.play_queued(ctx, PlayedRoom.reply(ctx, continuation))
    command = :sys.get_state(ctx.authority).speech_reply.command
    assert %CallEngine.Command.ContinueAgent{} = command

    context = %{
      PlayedRoom.hangup_context(ctx, :engine)
      | attachment: attachment,
        activation_id: activation,
        command_id: command.id,
        correlation_id: command.correlation_id
    }

    send(ctx.authority, {:vxpipe_platform_effect, coordinator, context, :hangup})
    assert %{timer: timer} = :sys.get_state(ctx.authority).sts_hangup
    assert Process.read_timer(timer) in 1..5_000
    PlayedRoom.complete(provider, "Goodbye!")
    assert_receive {:vxpipe_event, %TextOutput{text: "Goodbye!"}}, 1_000
    assert_receive {:DOWN, ^monitor, :process, _, {:shutdown, :agent_hangup}}, 1_000
  end
end
