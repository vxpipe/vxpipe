defmodule Vxpipe.CallEngine.RoomAuthority.SpeechWithLLMTest do
  use ExUnit.Case, async: false
  @moduletag :capture_log
  alias Vxpipe.CallEngine

  alias Vxpipe.CallEngine.{
    Flow,
    FlowCompiler,
    CallInvocation,
    TestAudioOutputSink,
    TestCallStartup
  }

  alias Vxpipe.CallEngine.TestFishLiveWire, as: Wire
  alias Vxpipe.CallEngine.Event.{TextOutput, ParticipantTranscription, AgentTurnCompleted}
  alias Vxpipe.AgentRuntime.ModelResponse

  setup do
    original = Application.fetch_env!(:vxpipe_call_engine, CallEngine.Application)

    runtime =
      Keyword.update!(
        original,
        :agent_runtime,
        &Keyword.put(&1, :fixture, {CallEngine.TestAgentRuntimeModelProvider, [owner: self()]})
      )

    Application.put_env(:vxpipe_call_engine, CallEngine.Application, runtime)
    on_exit(fn -> Application.put_env(:vxpipe_call_engine, CallEngine.Application, original) end)
    :ok
  end

  test "one authorized final invokes the participant LLM and only heard speech becomes history" do
    {wire, sink} = start_room(%{mode: "wait_for_input"})
    Wire.deliver(wire, %{"type" => "turn.eager", "turn_id" => "one", "text" => "uncommitted"})
    refute_received {:test_agent_runtime_stream, _, _}
    caller(wire, "one", "Can you help?")
    assert_receive {:test_agent_runtime_stream, model, request}, 2000
    assert List.last(request.messages).content =~ "Can you help?"

    Wire.deliver(wire, %{
      "type" => "turn.committed",
      "turn_id" => "one",
      "kind" => "turn",
      "text" => "Can you help?"
    })

    refute_received {:test_agent_runtime_stream, _, _}
    answer(model, "Of course.")
    hear(wire, sink, "Of course.")
    caller(wire, "two", "Thanks")
    assert_receive {:test_agent_runtime_stream, _, followup}, 2000

    assert Enum.count(
             followup.messages,
             &(&1.role == :assistant and is_binary(&1.content) and
                 String.contains?(&1.content, "Of course."))
           ) == 1
  end

  @tag :fish_usage
  test "Live 3 archives only played speech and keeps separately reported LLM tokens on one attempt" do
    {wire, sink} = start_room(%{mode: "wait_for_input"}, %{}, :archive)
    caller(wire, "one", "Can you help?")
    assert_receive {:test_agent_runtime_stream, model, _}, 2_000

    answer(model, "Of course.",
      usage: %{input_tokens: 17, output_tokens: 5, total_tokens: 22},
      provider_metadata: %{request_id: "reasoning-request"}
    )

    hear(wire, sink, "Of course.", replay: true)
    caller(wire, "two", "Next request")
    assert_receive {:test_agent_runtime_stream, _, _}, 2_000

    await_archived_caller("Next request")

    facts =
      for _ <- 1..4 do
        assert_receive {:test_archive_fact, %{kind: :usage_observed} = fact}, 2_000
        fact
      end

    refute_received {:test_archive_fact, %{kind: :usage_observed}}
    {[speech], tokens} = Enum.split_with(facts, &(&1.payload["capability"] == "speech_to_speech"))

    assert %{
             "outcome" => "succeeded",
             "provider" => %{"name" => "fish_audio", "model" => "live-3"},
             "measurement" => %{
               "quantity" => 20,
               "component" => "egress_audio",
               "unit" => "milliseconds",
               "mode" => "delta",
               "provenance" => "locally_measured",
               "status" => "final"
             }
           } = speech.payload

    refute Map.has_key?(speech.payload["provider"], "request_id")
    assert is_binary(speech.activation_id)
    assert is_binary(speech.participant_id)
    assert [attempt] = Enum.uniq(Enum.map(tokens, & &1.payload["attempt_id"]))
    assert is_binary(attempt) and attempt != speech.payload["attempt_id"]

    measures =
      for token <- tokens do
        assert token.activation_id == speech.activation_id
        assert token.participant_id == speech.participant_id

        assert %{
                 "capability" => "model_inference",
                 "outcome" => "succeeded",
                 "provider" => %{
                   "name" => "fixture",
                   "model" => "echo",
                   "request_id" => "reasoning-request"
                 },
                 "measurement" => %{
                   "quantity" => amount,
                   "component" => component,
                   "unit" => "tokens",
                   "mode" => "cumulative",
                   "status" => "final",
                   "provenance" => "provider_reported"
                 }
               } = token.payload

        if component == "total_tokens" do
          refute Map.has_key?(token.payload["measurement"], "included_in")
        else
          assert token.payload["measurement"]["included_in"] == "total_tokens"
        end

        {component, amount}
      end

    assert Enum.sort(measures) == [
             {"input_tokens", 17},
             {"output_tokens", 5},
             {"total_tokens", 22}
           ]
  end

  test "a fixed greeting is spoken once without asking the model for words" do
    {wire, sink} = start_room(%{mode: "fixed", text: "Hello there."})
    hear(wire, sink, "Hello there.")
    refute_received {:test_agent_runtime_stream, _, _}
  end

  for stage <- [:streaming, :finished] do
    @tag :fish_usage
    test "an interrupted #{stage} reply settles only the aligned prefix before the next request" do
      interrupt_reply(unquote(stage))
    end
  end

  defp interrupt_reply(stage) do
    {wire, sink} = start_room(%{mode: "wait_for_input"}, %{}, :archive)
    caller(wire, "one", "Can you help?")
    assert_receive {:test_agent_runtime_stream, model, _}, 2000

    if stage == :finished do
      answer(model, "One and two.")
    else
      # The current structured protocol buffers raw deltas. Exercise the
      # room's authorized speaker callback while generation is still active.
      assert_receive {:authority, authority}
      state = :sys.get_state(authority)
      [%{command: command}] = Map.values(state.agent_turns)

      send(
        authority,
        {:vxpipe_capability_text, GenServer.whereis(state.text_capability.pid), command,
         "One and two."}
      )
    end

    assert_receive {:live_sent, ^wire, %{"type" => "reply.text", "reply_id" => id}}, 2000

    if stage == :finished,
      do: assert_receive({:live_sent, ^wire, %{"type" => "reply.text", "last" => true}}, 2000)

    Wire.deliver(wire, %{"type" => "reply.started", "reply_id" => id, "at_ms" => 100})

    Wire.deliver(wire, %{"type" => "audio", "data" => Msgpax.Bin.new(:binary.copy(<<1, 0>>, 960))})

    assert_receive {:test_audio_output, ^sink, _}, 2000
    :ok = TestAudioOutputSink.playback_started(sink)
    :ok = TestAudioOutputSink.playback_progress(sink, 20, 40)
    Wire.deliver(wire, %{"type" => "reply.interrupted", "reply_id" => id, "final" => false})
    assert_receive {:test_audio_output_interrupt, ^sink, _, 20}, 2000
    caller(wire, "two", "Stop there")
    caller(wire, "three", "Wait for me")
    Wire.deliver(wire, %{"type" => "turn.speech_started", "turn_id" => "noise"})
    Wire.deliver(wire, %{"type" => "turn.dropped", "turn_id" => "noise"})
    refute_received {:test_agent_runtime_stream, _, _}
    Wire.deliver(wire, %{"type" => "reply.interrupted", "reply_id" => id, "final" => true})

    Wire.deliver(wire, %{
      "type" => "reply.done",
      "reply_id" => id,
      "status" => "interrupted",
      "heard_text" => "One",
      "unheard_text" => " and two.",
      "audio_end_ms" => 120,
      "basis" => "aligned"
    })

    assert_receive {:vxpipe_event, %TextOutput{text: "One", will_be_spoken: false}}, 2000
    refute_received {:vxpipe_event, %TextOutput{}}
    assert_receive {:test_agent_runtime_stream, next, request}, 2000

    assert Enum.any?(
             request.messages,
             &(&1.role == :assistant and is_binary(&1.content) and
                 String.contains?(&1.content, "One"))
           )

    refute Enum.any?(
             request.messages,
             &(is_binary(&1.content) and String.contains?(&1.content, "and two"))
           )

    refute_received {:vxpipe_event, %CallEngine.Event.AgentTurnFailed{}}
    assert List.last(request.messages).content =~ "Stop there"
    answer(next, "Sure.")
    hear(wire, sink, "Sure.")
    assert_receive {:test_agent_runtime_stream, _, third}, 2000
    assert List.last(third.messages).content =~ "Wait for me"
    caller(wire, "four", "After resumption")
    await_archived_caller("After resumption")

    assert_receive {:test_archive_fact,
                    %{
                      kind: :usage_observed,
                      payload: %{
                        "capability" => "speech_to_speech",
                        "provider" => %{"name" => "fish_audio", "model" => "live-3"},
                        "attempt_id" => interrupted,
                        "outcome" => "cancelled",
                        "measurement" => %{
                          "component" => "egress_audio",
                          "quantity" => 20,
                          "unit" => "milliseconds",
                          "provenance" => "locally_measured",
                          "status" => "final"
                        }
                      }
                    }},
                   2_000

    assert_receive {:test_archive_fact,
                    %{
                      kind: :usage_observed,
                      payload: %{
                        "capability" => "speech_to_speech",
                        "attempt_id" => resumed,
                        "outcome" => "succeeded",
                        "measurement" => %{"component" => "egress_audio", "quantity" => 20}
                      }
                    }},
                   2_000

    refute interrupted == resumed

    refute_received {:test_archive_fact,
                     %{kind: :usage_observed, payload: %{"capability" => "speech_to_speech"}}}
  end

  test "a model failure before speech releases the next turn" do
    {wire, sink} = start_room(%{mode: "wait_for_input"})
    caller(wire, "first", "Are you there?")
    assert_receive {:test_agent_runtime_stream, model, _}, 2000
    send(model, {:test_agent_runtime_response, {:error, :provider_unavailable}})
    assert_receive {:vxpipe_event, %CallEngine.Event.AgentTurnFailed{}}, 2000
    refute_received {:live_sent, ^wire, %{"type" => "reply.text"}}
    caller(wire, "second", "Can we proceed?")
    assert_receive {:test_agent_runtime_stream, next, _}, 2000
    answer(next, "Yes.")
    hear(wire, sink, "Yes.")
  end

  test "a reply interrupted before playback releases the next request without inventing speech" do
    {wire, sink} = start_room(%{mode: "wait_for_input"})
    caller(wire, "first", "Are you there?")
    assert_receive {:test_agent_runtime_stream, model, _}, 2000
    answer(model, "Unheard words.")
    assert_receive {:live_sent, ^wire, %{"type" => "reply.text", "reply_id" => id}}, 2000
    assert_receive {:live_sent, ^wire, %{"type" => "reply.text", "last" => true}}, 2000
    Wire.deliver(wire, %{"type" => "reply.interrupted", "reply_id" => id, "final" => false})
    caller(wire, "second", "Wait")

    Wire.deliver(wire, %{
      "type" => "reply.done",
      "reply_id" => id,
      "status" => "interrupted",
      "heard_text" => ""
    })

    assert_receive {:test_agent_runtime_stream, next, request}, 2000

    refute Enum.any?(
             request.messages,
             &(is_binary(&1.content) and String.contains?(&1.content, "Unheard words."))
           )

    refute_received {:vxpipe_event, %TextOutput{}}
    answer(next, "Sure.")
    hear(wire, sink, "Sure.")
  end

  test "a caller waiting on a generated greeting cannot take its reply slot" do
    {wire, sink} = start_room(%{mode: "generated"})
    assert_receive {:test_agent_runtime_stream, model, _}, 2000
    caller(wire, "early", "First question")
    answer(model, "Welcome.")
    hear(wire, sink, "Welcome.")
    assert_receive {:test_agent_runtime_stream, next, request}, 2000
    assert List.last(request.messages).content =~ "First question"
    answer(next, "Sure.")
    hear(wire, sink, "Sure.")
  end

  test "Live 3 remains the turn source with a separate caller recognizer configured" do
    {wire, sink} =
      start_room(%{mode: "wait_for_input"}, %{
        speech_to_text: %{provider: "morse_code", model: "morse"}
      })

    caller(wire, "one", "Can you help?")
    assert_receive {:test_agent_runtime_stream, model, _}, 2000
    answer(model, "Yes.")
    hear(wire, sink, "Yes.")
    refute_received {:test_agent_runtime_stream, _, _}
  end

  test "a generated greeting uses one LLM request and no native reply" do
    {wire, sink} = start_room(%{mode: "generated"})
    assert_receive {:test_agent_runtime_stream, model, _}, 2000
    answer(model, "Welcome.")
    hear(wire, sink, "Welcome.")
    refute_received {:test_agent_runtime_stream, _, _}
  end

  test "a slow blocking tool runs once and only its continuation may speak" do
    {wire, sink, execution} = pending_tool()

    Wire.deliver(wire, %{
      "type" => "turn.committed",
      "turn_id" => "one",
      "kind" => "turn",
      "text" => "Can you check?"
    })

    %{owner: provider} = :sys.get_state(wire)
    _ = :sys.get_state(provider)
    refute_received {:live_sent, ^wire, %{"type" => "reply.text"}}
    refute_received {:test_agent_runtime_stream, _, _}
    send(execution, :release_submitted_host_tool)

    assert_receive {:vxpipe_event, %CallEngine.Event.ToolCallCompleted{tool_call_id: "lookup"}},
                   2000

    assert_receive {:test_agent_runtime_stream, continuation, request}, 2000
    assert Enum.count(request.messages, &(&1.role == :tool and &1.tool_call_id == "lookup")) == 1

    [completion] =
      Enum.filter(
        request.messages,
        &(&1.origin == :engine and &1.content =~ "tool_invocation_completion")
      )

    assert completion.content =~ "verified"
    answer(continuation, "All done.")
    hear(wire, sink, "All done.")
    caller(wire, "two", "Next question")
    assert_receive {:test_agent_runtime_stream, _, followup}, 2000
    assert List.last(followup.messages).content =~ "Next question"
    refute_received {:submitted_host_tool_started, _, _}
    refute_received {:test_agent_runtime_stream, _, _}
  end

  test "a late tool result cannot speak over an immediate replacement" do
    {wire, sink, execution} = pending_tool()
    replacement = send_typed(true)
    # A tool may outlive its silent generation. The replacement always owns the hold.
    held = hear(wire, sink, "Please hold while I finish the current request.")
    assert held.command_id == replacement.id
    assert held.correlation_id == replacement.correlation_id
    send(execution, :release_submitted_host_tool)

    assert_receive {:vxpipe_event, %CallEngine.Event.ToolCallCompleted{tool_call_id: "lookup"}},
                   2000

    assert_receive {:test_agent_runtime_stream, next, request}, 2000
    assert List.last(request.messages).content =~ "Typed"
    answer(next, "Replacement.")
    hear(wire, sink, "Replacement.")
    caller(wire, "two", "Next question")
    assert_receive {:test_agent_runtime_stream, final, followup}, 2000
    assert List.last(followup.messages).content =~ "Next question"
    answer(final, "Go ahead.")
    hear(wire, sink, "Go ahead.")
    refute_received {:submitted_host_tool_started, _, _}
    refute_received {:live_sent, ^wire, %{"type" => "reply.text"}}
    refute_received {:test_agent_runtime_stream, _, _}
  end

  defp pending_tool do
    Application.put_env(:vxpipe_call_engine, :submitted_host_tool_observer, self())
    on_exit(fn -> Application.delete_env(:vxpipe_call_engine, :submitted_host_tool_observer) end)
    {wire, sink} = start_room(%{mode: "wait_for_input"}, %{}, :tool)
    caller(wire, "one", "Can you check?")
    assert_receive {:test_agent_runtime_stream, model, input}, 2000
    assert Enum.any?(input.tools, &(&1.name == "submitted_host_tool"))

    {:ok, operation} =
      Vxpipe.AgentRuntime.ToolCall.new(
        id: "lookup",
        name: "submitted_host_tool",
        arguments: %{"value" => "verified"}
      )

    {:ok, response} = ModelResponse.new(text: "", tool_calls: [operation])
    send(model, {:test_agent_runtime_response, {:ok, response}})
    assert_receive {:submitted_host_tool_started, execution, "verified"}, 2000
    {wire, sink, execution}
  end

  test "a data request sees the caller message exactly once" do
    {wire, sink} = start_room(%{mode: "wait_for_input"}, %{}, :data)
    assert_receive {:authority, authority}
    caller(wire, "one", "Look this up")
    assert_receive {:test_agent_runtime_stream, model, _}, 2000
    answer(model, "Sure.")
    hear(wire, sink, "Sure.")
    [log] = Map.values(:sys.get_state(authority).data_messages)
    assert ["Look this up"] = CallEngine.RoomAuthority.CallerMessages.messages(log)
  end

  test "a private data update reaches the participant LLM and only its answer is spoken" do
    alias Vxpipe.CallEngine.TestDataRequestVoice, as: Voice
    {wire, sink} = start_room(%{mode: "wait_for_input"}, %{}, :data)
    assert_receive {:data_context, context}
    lookup = Voice.request(context)
    assert {:ok, %{event_id: event}} = Voice.respond(lookup)
    assert_receive {:test_agent_runtime_stream, model, input}, 2000
    latest = List.last(input.messages)
    assert latest.origin == :engine

    assert %{"event" => "call_variables_updated", "data" => %{"event_id" => ^event}} =
             JSON.decode!(latest.content)

    assert {:ok, %{event_id: ^event}} = Voice.respond(lookup)
    refute_received {:live_sent, ^wire, %{"type" => "reply.text"}}
    answer(model, "Found it.")
    hear(wire, sink, "Found it.")
    caller(wire, "next", "What next?")
    assert_receive {:test_agent_runtime_stream, next, request}, 2000
    assert List.last(request.messages).content =~ "What next?"
    answer(next, "Go ahead.")
    hear(wire, sink, "Go ahead.")
    refute_received {:live_sent, ^wire, %{"type" => "reply.text"}}
    refute_received {:test_agent_runtime_stream, _, _}
  end

  test "a text-only turn never writes a speech reply" do
    {wire, _sink} = start_room(%{mode: "wait_for_input"})
    send_typed(false)
    assert_receive {:test_agent_runtime_stream, model, _}, 2000
    answer(model, "Read this.")
    assert_receive {:vxpipe_event, %TextOutput{text: "Read this.", will_be_spoken: false}}, 2000
    refute_received {:live_sent, ^wire, %{"type" => "reply.text"}}
  end

  test "run immediately can replace inference before speech starts" do
    {wire, sink} = start_room(%{mode: "wait_for_input"})
    caller(wire, "one", "Not yet")
    assert_receive {:test_agent_runtime_stream, _, _}, 2000
    send_typed(true)
    assert_receive {:test_agent_runtime_stream, model, _}, 2000
    answer(model, "Instead.")
    hear(wire, sink, "Instead.")
  end

  test "a failed greeting frees callers waiting for it" do
    {wire, sink} = start_room(%{mode: "generated"})
    assert_receive {:test_agent_runtime_stream, model, _}, 2000
    caller(wire, "early", "First question")
    send(model, {:test_agent_runtime_response, {:error, :provider_unavailable}})
    assert_receive {:vxpipe_event, %CallEngine.Event.AgentTurnFailed{}}, 2000
    assert_receive {:test_agent_runtime_stream, next, request}, 2000
    assert List.last(request.messages).content =~ "First question"
    answer(next, "Sure.")
    hear(wire, sink, "Sure.")
  end

  for phase <- [:submitted, :audible] do
    test "an immediate typed turn replaces the #{phase} reply exactly once" do
      replace_reply(unquote(phase))
    end
  end

  defp replace_reply(phase) do
    {wire, sink} = start_room(%{mode: "wait_for_input"})
    caller(wire, "one", "Can you help?")
    assert_receive {:test_agent_runtime_stream, first, _}, 2000
    answer(first, "Old words.")
    assert_receive {:live_sent, ^wire, %{"type" => "reply.text", "reply_id" => id}}, 2000
    assert_receive {:live_sent, ^wire, %{"type" => "reply.text", "last" => true}}, 2000

    if phase == :audible do
      Wire.deliver(wire, %{"type" => "reply.started", "reply_id" => id, "at_ms" => 100})

      Wire.deliver(wire, %{
        "type" => "audio",
        "data" => Msgpax.Bin.new(:binary.copy(<<1, 0>>, 960))
      })

      assert_receive {:test_audio_output, ^sink, _}, 2000
      :ok = TestAudioOutputSink.playback_started(sink)
      :ok = TestAudioOutputSink.playback_progress(sink, 20, 40)
    end

    replacement = send_typed(true)
    assert_receive {:live_sent, ^wire, %{"type" => "reply.cancel", "reply_id" => ^id}}, 2000

    Wire.deliver(wire, %{
      "type" => "reply.done",
      "status" => "cancelled",
      "reply_id" => id,
      "heard_text" => "Old",
      "basis" => "aligned",
      "audio_end_ms" => 120
    })

    assert_receive {:vxpipe_event, %CallEngine.Event.AgentTurnInterrupted{} = event}, 2000
    assert event.interruption_correlation_id == replacement.correlation_id
    assert event.interrupted_by_participant_id == replacement.participant_id
    assert event.interruption_command_id == replacement.id
    assert_receive {:test_agent_runtime_stream, next, request}, 2000

    if phase == :audible do
      assert_receive {:vxpipe_event, %TextOutput{text: "Old"}}, 2000

      assert Enum.any?(
               request.messages,
               &(&1.role == :assistant and is_binary(&1.content) and
                   String.contains?(&1.content, "Old"))
             )
    end

    caller(wire, "next", "Another question")
    answer(next, "New.")
    hear(wire, sink, "New.")
    assert_receive {:test_agent_runtime_stream, _, after_typed}, 2000
    assert List.last(after_typed.messages).content =~ "Another question"
    refute_received {:vxpipe_event, %CallEngine.Event.AgentTurnInterrupted{}}
    refute_received {:vxpipe_event, %CallEngine.Event.AgentTurnFailed{}}
  end

  defp send_typed(audio) do
    assert_receive {:typed_options, opts}

    assert {:ok, command} =
             CallEngine.Command.SendText.new(
               opts ++
                 [
                   correlation_id: "typed",
                   content: "Typed",
                   run_immediately: true,
                   audio_response: audio,
                   deadline: DateTime.add(DateTime.utc_now(), 5, :second)
                 ]
             )

    assert :ok = CallEngine.TestTransferConnection.send_text(command)
    command
  end

  # Archive writes are asynchronous. Wait for a later fact before checking for duplicate usage.
  defp await_archived_caller(text) do
    assert_receive {:test_archive_fact,
                    %{kind: :participant_transcription_final, payload: %{"text" => ^text}}},
                   2_000
  end

  defp caller(wire, id, text) do
    Wire.deliver(wire, %{"type" => "turn.speech_started", "turn_id" => id})

    Wire.deliver(wire, %{
      "type" => "turn.committed",
      "turn_id" => id,
      "kind" => "turn",
      "text" => text
    })

    assert_receive {:vxpipe_event, %ParticipantTranscription{final: true, text: ^text}}, 2000
  end

  defp answer(model, text, options \\ []) do
    json =
      JSON.encode!(%{
        "type" => "participant_message",
        "participant_id" => "assistant",
        "agent_mode" => "speaker",
        "message" => text
      })

    {:ok, response} = ModelResponse.new([text: json, tool_calls: []] ++ options)
    send(model, {:test_agent_runtime_response, {:ok, response}})
  end

  defp hear(wire, sink, text, options \\ []) do
    assert_receive {:live_sent, ^wire,
                    %{"type" => "reply.text", "text" => ^text, "reply_id" => id}},
                   2000

    assert_receive {:live_sent, ^wire,
                    %{"type" => "reply.text", "last" => true, "reply_id" => ^id}},
                   2000

    refute_received {:vxpipe_event, %TextOutput{}}
    Wire.deliver(wire, %{"type" => "reply.started", "reply_id" => id, "at_ms" => 400})
    pcm = :binary.copy(<<1, 0>>, 480)
    Wire.deliver(wire, %{"type" => "audio", "data" => Msgpax.Bin.new(pcm)})

    receipt = %{
      "type" => "reply.done",
      "status" => "completed",
      "reply_id" => id,
      "heard_text" => text,
      "basis" => "aligned",
      "audio_end_ms" => 420
    }

    Wire.deliver(wire, receipt)
    if options[:replay], do: Wire.deliver(wire, receipt)

    assert_receive {:test_audio_output, ^sink, _}, 2000
    assert_receive {:test_audio_output_finish, ^sink, _}, 2000
    refute_received {:vxpipe_event, %TextOutput{}}
    :ok = TestAudioOutputSink.playback_started(sink)
    :ok = TestAudioOutputSink.playback_progress(sink, 20, 20)
    :ok = TestAudioOutputSink.playback_completed(sink)
    assert_receive {:vxpipe_event, %TextOutput{text: ^text}}, 2000
    assert_receive {:vxpipe_event, %AgentTurnCompleted{} = completed}, 2000
    refute_received {:vxpipe_event, %AgentTurnCompleted{}}
    completed
  end

  defp start_room(opening, caller_options \\ %{}, fixture \\ :plain) do
    source = %{
      schema_version: Flow.schema_version(),
      wait_sounds: %{call_setup: nil},
      incoming_call: %{caller: "caller", handled_by: "assistant"},
      defaults: %{
        model_type: "speech_to_speech",
        capabilities: %{
          llm: %{provider: "fixture", model: "echo"},
          speech_to_speech: %{provider: "fish_audio", model: "live-3"}
        }
      },
      participants: %{
        "caller" => %{
          type: "human",
          connection: %{service: "web", mode: "receive", admission: "start_call"}
        },
        "assistant" => %{
          type: "agent",
          prompt: "Help the caller.",
          first_message: opening,
          tools: %{},
          transfers: []
        }
      }
    }

    source = update_in(source, [:defaults, :capabilities], &Map.merge(&1, caller_options))

    source =
      case fixture do
        :tool ->
          put_in(source, [:participants, "assistant", :tools], %{
            "submitted_host_tool" => %{
              type: "host",
              tool: "submitted_host_tool",
              conversation_mode: "blocking"
            }
          })

        :data ->
          source
          |> Map.put(:call_variables, %{sections: CallEngine.TestDataRequestVoice.sections()})
          |> put_in([:participants, "assistant", :variable_permissions], %{"crm" => ["read"]})
          |> put_in(
            [:participants, "assistant", :tools],
            CallEngine.TestDataRequestVoice.tools(%{})
          )

        other when other in [:plain, :archive] ->
          source
      end

    assert {:ok, flow} = Flow.new(source, resource_id: "speech-llm", revision: 1)

    assert {:ok, invocation} =
             CallInvocation.new(
               %{flow: %{id: "speech-llm", revision: 1}, transport: %{type: "web"}},
               tenant_id: "tenant-llm",
               actor_id: "operator"
             )

    assert {:ok, plan} =
             FlowCompiler.compile(flow, invocation, %{
               host_tools: %{"submitted_host_tool" => CallEngine.TestSubmittedHostTool}
             })

    plan = if fixture == :data, do: CallEngine.TestDataRequestVoice.pin(plan, flow), else: plan
    sink = start_supervised!({TestAudioOutputSink, observer: self()})
    bindings = %{{plan.tenant_id, "fish_audio", "default"} => %{"api_key" => "test-only"}}

    options = [
      credential_source: {CallEngine.TestTenantCredentialSource, {:await, self(), bindings}}
    ]

    options =
      if fixture == :archive do
        Keyword.put(options, :archive,
          enabled: true,
          writer: {CallEngine.TestCollectingArchiveWriter, self()},
          maximum_pending_facts: 128,
          retry_delay_ms: 5,
          drain_timeout_ms: 1_000
        )
      else
        options
      end

    assert {:ok, room} = TestCallStartup.start_call(plan, options)
    [{authority, _}] = Registry.lookup(CallEngine.RoomRegistry, {plan.tenant_id, plan.room_id})
    send(self(), {:authority, authority})
    track = %{track_id: "microphone", codec: :linear16, sample_rate: 16000, channels: 1}

    assert {:ok, _} =
             TestCallStartup.attach_caller(plan, room, sink,
               input_track: track,
               connection_id: "speech-caller"
             )

    send(
      self(),
      {:typed_options,
       [
         tenant_id: plan.tenant_id,
         actor_id: plan.actor_id,
         room_id: plan.room_id,
         incarnation_id: room.incarnation_id,
         participant_id: plan.participants[plan.entry_caller].participant_id,
         connection_id: "speech-caller"
       ]}
    )

    TestCallStartup.install_sts_fixture(authority,
      wire_module: Wire,
      wire_options: [observer: self()]
    )

    assert_receive {:live_wire, wire}, 2000
    assert_receive {:live_sent, ^wire, %{"type" => "session.start"}}, 2000

    Wire.ready(wire)

    TestCallStartup.await_ready(plan.room_id, sink)

    if fixture == :data do
      ctx =
        CallEngine.TestDataRequestVoice.context(
          plan,
          room,
          plan.participants[plan.entry_caller],
          "speech-caller"
        )

      send(self(), {:data_context, ctx})
    end

    {wire, sink}
  end
end
