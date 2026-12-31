defmodule Vxpipe.CallEngine.RoomAuthority.SpeechWithLLMTest do
  use ExUnit.Case, async: false
  @moduletag :capture_log
  alias Vxpipe.CallEngine

  alias Vxpipe.CallEngine.{
    TestAudioOutputSink,
    TestCallStartup
  }

  alias Vxpipe.CallEngine.TestFishLiveWire, as: Wire
  alias Vxpipe.CallEngine.Event.{TextOutput, ParticipantTranscription, AgentTurnCompleted}
  alias Vxpipe.AgentRuntime.ModelResponse

  import Vxpipe.CallEngine.TestFishLiveRoom, only: [answer: 2, answer: 3]

  setup do
    CallEngine.TestFishLiveRoom.install_model()
  end

  alias Vxpipe.CallEngine.TestPlayedSpeechRoom, as: PlayedRoom

  @tag :played_speech
  test "an assisted reply with recognition off releases the next request without inventing spoken history" do
    ctx = PlayedRoom.room(:agent_disabled)
    assert is_nil(PlayedRoom.answer_and_play(ctx))
    PlayedRoom.ask(ctx, 1, "Then what?")
    assert_receive {:test_agent_runtime_stream, _, request}, 2000
    assert List.last(request.messages).content =~ "Then what?"
    refute Enum.any?(request.messages, &(&1.role == :assistant and &1.content == "Hello world."))
    refute_received {:allocated, _, _}
    refute_received {:vxpipe_event, %TextOutput{}}
  end

  @tag :played_speech
  test "a recognition failure during assisted playback does not block the next question" do
    ctx = PlayedRoom.room(:agent_streaming)
    {turn, origin} = PlayedRoom.queue_reply(ctx)
    provider = ctx.provider

    assert :ok =
             GenServer.call(
               provider,
               {:emit, :response_started,
                [turn_ref: turn, response_index: 1, response_context: origin]}
             )

    assert_receive {:sts_output_permitted, ^provider, _, ^turn, output}, 1000
    assert {:ok, _} = GenServer.call(provider, {:output, output, :binary.copy(<<5, 2>>, 960)})
    assert_receive {:test_audio_output, _, %{playout_clock: clock}}, 1000
    assert_receive {:vxpipe_speech_credit, _, ^output, _, :ok}, 1000
    CallEngine.Media.PlayoutClock.confirm(clock, 20)
    assert_receive {:allocated, stt, _}, 1000
    assert_receive {:clip_command, ^stt, {:audio, _}, from}, 1000
    GenServer.reply(from, {:error, :unavailable})
    assert_receive {:test_archive_fact, %{kind: :agent_transcript_unavailable}}, 2000
    assert :sys.get_state(ctx.authority).speech_reply.ref == turn

    :ok =
      GenServer.call(provider, {:emit, :output_completed, [turn_ref: turn, request_ref: output]})

    assert_receive {:test_audio_output_finish, _, _}, 1000
    :ok = TestAudioOutputSink.playback_progress(ctx.sink, 40, 40)
    :ok = TestAudioOutputSink.playback_completed(ctx.sink)
    PlayedRoom.ask(ctx, 1, "Then what?")
    assert_receive {:test_agent_runtime_stream, _, request}, 2000
    assert List.last(request.messages).content =~ "Then what?"
    refute_received {:vxpipe_event, %TextOutput{}}
  end

  @tag :played_speech
  test "a recognition gap before the end of inference leaves speech input open until playback" do
    ctx = PlayedRoom.room(:agent_streaming)
    PlayedRoom.ask(ctx, 0, "Say hello?")
    assert_receive {:test_agent_runtime_stream, model, _}, 2_000
    state = :sys.get_state(ctx.authority)
    reply = state.speech_reply

    updated =
      CallEngine.RoomAuthority.SpeechReplies.recognized(state, ctx.capability, reply.ref, nil)

    assert updated.speech_reply.reducer.phase == :open
    _ = PlayedRoom.reply(ctx, model)
  end

  @tag :played_speech
  test "recognized punctuation is the only spoken history for the next inference" do
    ctx = PlayedRoom.room(:agent)
    provider = PlayedRoom.answer_and_play(ctx)
    PlayedRoom.ask(ctx, 1, "Then what?")
    _ = :sys.get_state(ctx.capability)
    _ = :sys.get_state(ctx.authority)
    refute_receive {:test_agent_runtime_stream, _, _}, 100
    PlayedRoom.complete(provider, "Hello, world!")
    assert_receive {:vxpipe_event, %TextOutput{text: "Hello, world!"}}, 1_000
    assert_receive {:test_agent_runtime_stream, _, request}, 2_000
    assert List.last(request.messages).content =~ "Then what?"
    spoken = Enum.filter(request.messages, &(&1.role == :assistant and is_binary(&1.content)))
    assert Enum.count(spoken, &String.contains?(&1.content, "Hello, world!")) == 1
    refute Enum.any?(spoken, &String.contains?(&1.content, "Hello world."))
    refute_receive {:test_agent_runtime_stream, _, _}, 100
    refute_received {:vxpipe_event, %TextOutput{}}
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

  @tag :caller_boundary
  @tag :selected_caller
  test "overlapping caller recognition and provider onset interrupt Live 3 only once" do
    interrupt_reply(:finished, :selected)
  end

  defp interrupt_reply(stage, policy \\ :legacy) do
    {wire, sink, source} =
      if policy == :selected do
        selected_room(:archive, "wait_for_input", %{save_transcripts: true})
      else
        {wire, sink} = start_room(%{mode: "wait_for_input"}, %{}, :archive)
        {wire, sink, nil}
      end

    overlapping_caller(source, wire, "one", "Can you help?")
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
    overlapping_caller(source, wire, "two", "Stop there")
    overlapping_caller(source, wire, "three", "Wait for me")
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
    overlapping_caller(source, wire, "four", "After resumption")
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

    refute_received {:test_audio_output_interrupt, ^sink, _, _}
    refute_received {:live_sent, ^wire, %{"type" => "reply.cancel"}}
    refute interrupted == resumed

    refute_received {:test_archive_fact,
                     %{kind: :usage_observed, payload: %{"capability" => "speech_to_speech"}}}
  end

  defp overlapping_caller(nil, wire, id, text), do: caller(wire, id, text)

  defp overlapping_caller(authority, wire, id, text) do
    {start, finish} = recognition(authority, text)
    send(authority, start)
    Wire.deliver(wire, %{"type" => "turn.speech_started", "turn_id" => id})
    send(authority, start)
    send(authority, finish)

    Wire.deliver(wire, %{
      "type" => "turn.committed",
      "turn_id" => id,
      "kind" => "turn",
      "text" => "Other"
    })

    assert_receive {:vxpipe_event, %ParticipantTranscription{final: true, text: ^text}}, 2000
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

  @tag :selected_caller
  test "selected recognition supplies one Live 3 reply even when Fish commits another transcript" do
    {wire, sink} =
      start_room(
        %{mode: "wait_for_input"},
        %{
          speech_to_text: %{provider: "morse_code", model: "morse"}
        },
        :plain,
        transcript_policy: :selected,
        media_policy: %{save_transcripts: false}
      )

    assert_receive {:authority, authority}
    Wire.deliver(wire, %{"type" => "turn.speech_started", "turn_id" => "one"})

    Wire.deliver(wire, %{
      "type" => "turn.committed",
      "turn_id" => "one",
      "kind" => "turn",
      "text" => "Native"
    })

    recognize(authority, "Selected")

    assert_receive {:test_agent_runtime_stream, model, request}, 2000
    assert List.last(request.messages).content =~ "Selected"
    assert_receive {:vxpipe_event, %ParticipantTranscription{final: true, text: "Selected"}}, 2000
    answer(model, "Of course.")
    hear(wire, sink, "Of course.")
    refute_received {:vxpipe_event, %ParticipantTranscription{final: true, text: "Native"}}
    refute_received {:test_agent_runtime_stream, _, _}
  end

  @tag :selected_caller
  test "a second selected caller turn queues behind speech and never cancels the provider" do
    {wire, sink, authority} = selected_room(:data)
    recognize(authority, "Repeat")
    assert_receive {:test_agent_runtime_stream, first, _}, 2000
    answer(first, "Yes.")
    assert_receive {:live_sent, ^wire, %{"type" => "reply.text", "reply_id" => id} = packet}, 2000
    refute Map.has_key?(packet, "for")
    send(self(), {:live_sent, wire, packet})

    recognize(authority, "Repeat")
    assert [{_, %{last_text: "Repeat"}}] = :sys.get_state(authority).speech_reply.pending
    refute_received {:live_sent, _, %{"type" => "reply.cancel"}}
    refute_received {:test_agent_runtime_stream, _, _}
    hear(wire, sink, "Yes.")

    assert_receive {:test_agent_runtime_stream, second, request}, 2000
    assert List.last(request.messages).content =~ "Repeat"
    answer(second, "Again.")

    assert_receive {:live_sent, ^wire, %{"type" => "reply.text", "reply_id" => next} = speech},
                   2000

    refute Map.has_key?(speech, "for")
    refute next == id
    send(self(), {:live_sent, wire, speech})
    hear(wire, sink, "Again.")
    [log] = Map.values(:sys.get_state(authority).data_messages)
    assert ["Repeat", "Repeat"] = CallEngine.RoomAuthority.CallerMessages.messages(log)
    refute_received {:test_agent_runtime_stream, _, _}
  end

  @tag :selected_caller
  test "a pending selected question waits for a greeting then uses its original authority" do
    {wire, sink, authority} = selected_room(:plain, "generated")
    assert_receive {:test_agent_runtime_stream, model, _}, 2000
    recognize(authority, "First question")
    assert [{_, _}] = :sys.get_state(authority).speech_reply.pending
    answer(model, "Welcome.")
    hear(wire, sink, "Welcome.")
    assert_receive {:test_agent_runtime_stream, next, request}, 2000
    assert List.last(request.messages).content =~ "First question"
    answer(next, "Sure.")
    hear(wire, sink, "Sure.")
  end

  @tag :selected_caller
  test "a denied caller transcript cannot be used for inference or data requests" do
    {_, _, authority} =
      selected_room(:data, "wait_for_input", %{transcript_routes: %{}, save_transcripts: true})

    recognize(authority, "Hidden")
    state = :sys.get_state(authority)
    assert state.sts_last_input == :unavailable
    assert state.agent_turns == %{}
    assert state.data_messages == %{}
    refute_received {:test_agent_runtime_stream, _, _}
  end

  @tag :selected_caller
  test "an old human final cannot publish or trigger a replacement activation" do
    {_, _, authority} = selected_room(:data)
    {start, finish} = recognition(authority, "Old")
    send(authority, start)
    state = :sys.get_state(authority)
    assert state.connections["speech-caller"].speech_to_text.turn != nil

    :sys.replace_state(authority, fn state ->
      put_in(state.speech_to_speech_capability.activation_id, "replacement")
    end)

    send(authority, finish)
    state = :sys.get_state(authority)
    assert state.agent_turns == %{}
    assert state.data_messages == %{}
    refute_received {:vxpipe_event, %ParticipantTranscription{final: true, text: "Old"}}
  end

  @tag :selected_caller
  test "a late Fish final and a duplicate selected final cannot admit a second request" do
    {wire, sink, authority} = selected_room(:data)
    {start, finish} = recognition(authority, "One question")
    send(authority, start)
    send(authority, finish)
    assert_receive {:test_agent_runtime_stream, model, request}, 2000
    assert List.last(request.messages).content =~ "One question"
    send(authority, finish)
    Wire.deliver(wire, %{"type" => "turn.speech_started", "turn_id" => "late"})

    Wire.deliver(wire, %{
      "type" => "turn.committed",
      "turn_id" => "late",
      "kind" => "turn",
      "text" => "Different"
    })

    answer(model, "OK.")
    hear(wire, sink, "OK.")
    [log] = Map.values(:sys.get_state(authority).data_messages)
    assert ["One question"] = CallEngine.RoomAuthority.CallerMessages.messages(log)
    assert_receive {:vxpipe_event, %ParticipantTranscription{final: true, text: "One question"}}
    refute_received {:vxpipe_event, %ParticipantTranscription{final: true, text: "One question"}}
    refute_received {:vxpipe_event, %ParticipantTranscription{final: true, text: "Different"}}
    refute_received {:test_agent_runtime_stream, _, _}
  end

  @tag :selected_caller
  test "a selected blank endpoint cannot commit a partial or enter caller history" do
    {_, _, authority} = selected_room(:data)
    {start, {:vxpipe_stt_signal, stt, identity, finish}} = recognition(authority, "   ")
    send(authority, start)

    send(
      authority,
      {:vxpipe_stt_signal, stt, identity, %{finish | kind: :transcript_updated, text: "Partial"}}
    )

    send(authority, {:vxpipe_stt_signal, stt, identity, finish})
    state = :sys.get_state(authority)
    assert state.sts_last_input == :unavailable
    assert state.agent_turns == %{}
    assert state.data_messages == %{}
    refute_received {:test_agent_runtime_stream, _, _}
  end

  @tag :selected_caller
  @tag :caller_boundary
  test "an overlapping onset retires an early lookup before a late final can answer it" do
    {_, _, authority} = selected_room(:data)
    {start, finish} = recognition(authority, "Abandoned")
    send(authority, start)
    waiter = {self(), make_ref()}

    :sys.replace_state(authority, fn state ->
      id = state.connections["speech-caller"].speech_to_text.turn.command_id
      ctx = %{native_turn: id, connection_id: "speech-caller"}
      {:noreply, state} = CallEngine.RoomAuthority.NativeInput.admit(state, ctx, waiter)
      state
    end)

    recognize(authority, "Current")
    send(authority, finish)
    [log] = Map.values(:sys.get_state(authority).data_messages)
    assert ["Current"] = CallEngine.RoomAuthority.CallerMessages.messages(log)
    {_, ref} = waiter
    assert_received {^ref, {:error, :forbidden}}
    assert_receive {:test_agent_runtime_stream, _, request}, 2000
    assert List.last(request.messages).content =~ "Current"
    refute_received {:test_agent_runtime_stream, _, _}
  end

  @tag :selected_caller
  @tag :caller_boundary
  test "only the endpoint of two cumulative segments or a local cutoff can admit a reply" do
    alias CallEngine.Speech.STTSegments
    {wire, sink, authority} = selected_room(:data)

    {:ok, segments, [_, {:transcript, first}]} =
      STTSegments.accept(%STTSegments{}, {:segment, 0, "Open", true})

    {:ok, ^segments, []} = STTSegments.accept(segments, {:segment, 0, "Open", true})

    {:ok, segments, [{:transcript, second}]} =
      STTSegments.accept(segments, {:segment, 1, "today?", true})

    {:ok, _, [{:turn_ended, fields}]} = STTSegments.accept(segments, {:pause, 1})

    {start, {:vxpipe_stt_signal, stt, identity, finish}} =
      recognition(authority, Keyword.fetch!(fields, :text))

    send(authority, start)

    for {update, sequence} <- [{first, 2}, {second, 3}] do
      partial = %{
        finish
        | provider_sequence: sequence,
          kind: :transcript_updated,
          text: Keyword.fetch!(update, :text)
      }

      send(authority, {:vxpipe_stt_signal, stt, identity, partial})
    end

    assert :sys.get_state(authority).agent_turns == %{}
    send(authority, {:vxpipe_stt_signal, stt, identity, %{finish | provider_sequence: 4}})
    assert_receive {:test_agent_runtime_stream, model, request}, 2000
    assert List.last(request.messages).content =~ "Open today?"
    answer(model, "Yes.")
    hear(wire, sink, "Yes.")

    {start, {:vxpipe_stt_signal, stt, identity, finish}} = recognition(authority, "Until when?")
    send(authority, start)
    send(authority, {:vxpipe_stt_signal, stt, identity, %{finish | kind: :transcript_updated}})
    assert :sys.get_state(authority).agent_turns == %{}

    send(
      authority,
      {:vxpipe_stt_signal, stt, identity, %{finish | provider_sequence: 3, trigger: "local_gap"}}
    )

    assert_receive {:test_agent_runtime_stream, _, followup}, 2000
    assert List.last(followup.messages).content =~ "Until when?"
    [log] = Map.values(:sys.get_state(authority).data_messages)
    assert ["Open today?", "Until when?"] = CallEngine.RoomAuthority.CallerMessages.messages(log)
    refute_received {:test_agent_runtime_stream, _, _}
  end

  @tag :selected_caller
  @tag :caller_boundary
  test "revoking the caller's presence invalidates a previously admitted queued question" do
    {_, _, authority} = selected_room(:plain, "generated")
    assert_receive {:test_agent_runtime_stream, _, _}, 2000
    recognize(authority, "Previous")
    state = :sys.get_state(authority)
    [{_, turn}] = state.speech_reply.pending
    evidence = turn.evidence
    owner = state.speech_reply.owner
    assert CallEngine.RoomAuthority.CallerTranscript.authorized_final?(state, owner, evidence)

    assert {:ok, _} =
             CallEngine.MediaPolicy.Authority.leave(
               state.media_policy_authority,
               evidence.participant_id
             )

    refute CallEngine.RoomAuthority.CallerTranscript.authorized_final?(state, owner, evidence)
  end

  @tag :selected_caller
  @tag :caller_boundary
  test "a data wait at greeting settlement preserves every queued question until release" do
    {wire, sink, authority} = selected_room(:data, "generated")
    assert_receive {:test_agent_runtime_stream, model, _}, 2000
    recognize(authority, "First")
    recognize(authority, "Second")

    :sys.replace_state(authority, fn state ->
      {key, id, activation} = CallEngine.RoomAuthority.VariableUpdates.requester(state)

      wait = %{
        participant_key: key,
        participant_id: id,
        activation_id: activation,
        connection: {"speech-caller", state.connections["speech-caller"].attachment},
        id: "data-wait",
        timer: nil
      }

      %{state | data_wait: wait}
    end)

    answer(model, "Welcome.")
    hear(wire, sink, "Welcome.")
    assert [_, _] = :sys.get_state(authority).speech_reply.pending
    refute_received {:test_agent_runtime_stream, _, _}
    :sys.replace_state(authority, &CallEngine.RoomAuthority.DataInput.foreground(&1, nil))
    assert_receive {:test_agent_runtime_stream, next, request}, 2000
    assert List.last(request.messages).content =~ "First"
    answer(next, "One.")
    hear(wire, sink, "One.")
    assert_receive {:test_agent_runtime_stream, _, following}, 2000
    assert List.last(following.messages).content =~ "Second"
  end

  @tag :selected_caller
  test "replaying a queued commit cannot strand a later distinct turn" do
    {wire, sink, authority} = selected_room(:plain, "generated")
    assert_receive {:test_agent_runtime_stream, model, _}, 2000
    recognize(authority, "First")
    [{ref, turn}] = :sys.get_state(authority).speech_reply.pending

    :sys.replace_state(
      authority,
      &CallEngine.RoomAuthority.SpeechReplies.committed(&1, ref, turn)
    )

    recognize(authority, "Second")

    assert [{^ref, _}, {_, %{last_text: "Second"}}] =
             :sys.get_state(authority).speech_reply.pending

    answer(model, "Welcome.")
    hear(wire, sink, "Welcome.")
    assert_receive {:test_agent_runtime_stream, next, request}, 2000
    assert List.last(request.messages).content =~ "First"
    answer(next, "One.")
    hear(wire, sink, "One.")
    assert_receive {:test_agent_runtime_stream, _, second}, 2000
    assert List.last(second.messages).content =~ "Second"
    refute_received {:test_agent_runtime_stream, _, _}
  end

  @tag :selected_caller
  @tag :caller_recovery
  test "recovery invalidates the last lookup and a question from the failed generation" do
    {wire, sink, authority} = selected_room(:data, "generated")
    assert_receive {:test_agent_runtime_stream, model, _}, 2_000
    recognize(authority, "Before the gap")
    assert [{_, _}] = :sys.get_state(authority).speech_reply.pending
    {peer, _, token} = stall(authority)
    assert :sys.get_state(authority).sts_last_input == :unavailable
    send(authority, {:caller_recovery_prepared, peer, "speech-caller", token, {:ok, 1}})
    assert_receive {:play_caller_recovery, ^authority, ^token, :hearing, 1}, 2_000
    send(authority, {:caller_recovery_playout, peer, "speech-caller", token, :completed})
    assert_receive {:play_caller_recovery, ^authority, ^token, :repeat, 1}, 2_000
    send(authority, {:caller_recovery_playout, peer, "speech-caller", token, :completed})
    answer(model, "Welcome.")
    hear(wire, sink, "Welcome.")
    state = :sys.get_state(authority)
    assert state.speech_reply.pending == []
    assert state.agent_turns == %{}
    [log] = Map.values(state.data_messages)
    assert ["Before the gap"] = CallEngine.RoomAuthority.CallerMessages.messages(log)
    refute_received {:test_agent_runtime_stream, _, _}
  end

  @tag :selected_caller
  @tag :caller_recovery
  test "eligible recognition recovery replaces the selected generation and only the repeat can reply" do
    {_, _, authority} = selected_room(:plain)
    {peer, stt, token} = stall(authority)
    old = :sys.get_state(stt).session
    send(authority, {:caller_recovery_prepared, peer, "speech-caller", token, {:ok, 1}})
    assert_receive {:play_caller_recovery, ^authority, ^token, :hearing, 1}, 2_000
    send(authority, {:caller_recovery_playout, peer, "speech-caller", token, :completed})
    assert_receive {:play_caller_recovery, ^authority, ^token, :repeat, 1}, 2_000
    refute :sys.get_state(stt).session.generation == old.generation
    send(authority, {:caller_recovery_playout, peer, "speech-caller", token, :completed})
    recognize(authority, "Repeat")
    assert_receive {:test_agent_runtime_stream, _, request}, 2000
    assert List.last(request.messages).content =~ "Repeat"
    assert :sys.get_state(authority).connections["speech-caller"].speech_recovery == :eligible
    refute_received {:vxpipe_connection_unavailable, _}
  end

  @tag :selected_caller
  @tag :caller_recovery
  test "exhausted recognition cannot trigger a new request during carrier exit" do
    {_, _, authority} = selected_room(:plain)
    {peer, _, token} = stall(authority)
    send(authority, {:caller_recovery_prepared, peer, "speech-caller", token, {:error, :failed}})
    assert_receive {:vxpipe_connection_unavailable, :speech_to_text_unavailable}, 2_000
    recognize(authority, "Late")
    assert :sys.get_state(authority).agent_turns == %{}
    refute_received {:test_agent_runtime_stream, _, _}
  end

  defp stall(authority) do
    connection = :sys.get_state(authority).connections["speech-caller"]
    stt = connection.speech_to_text.capability
    send(authority, {:caller_recovery_bound, connection.pid, "speech-caller"})
    _ = :sys.get_state(authority)
    assert %{session: session, caller_recovery_enabled?: true} = :sys.get_state(stt)
    send(stt, {:vxpipe_speech_closed, session, :provider_failed})
    assert_receive {:prepare_caller_recovery, ^authority, token}, 2_000
    {connection.pid, stt, token}
  end

  for stale <- [:attachment, :activation] do
    @tag :selected_caller
    @tag :native_queue
    test "a queued native caller cannot authorize another #{stale}" do
      {wire, sink} = start_room(%{mode: "generated"}, %{}, :plain, transcript_policy: :selected)
      assert_receive {:authority, authority}
      assert_receive {:test_agent_runtime_stream, model, _}, 2000
      caller(wire, "one", "Old")
      assert [{_, _}] = :sys.get_state(authority).speech_reply.pending
      :sys.replace_state(authority, &invalidate(&1, unquote(stale)))
      answer(model, "Welcome.")
      hear(wire, sink, "Welcome.")
      state = :sys.get_state(authority)
      assert state.speech_reply.pending == []
      assert state.agent_turns == %{}
      refute_received {:test_agent_runtime_stream, _, _}
    end
  end

  for stale <- [:attachment, :activation, :epoch, :held, :retired] do
    @tag :dequeue_source
    @tag :selected_caller
    test "a queued selected turn is discarded after changing #{stale}" do
      {wire, sink, authority} = selected_room(:plain, "generated")
      assert_receive {:test_agent_runtime_stream, model, _}, 2000
      recognize(authority, "Old")
      assert [{_, _}] = :sys.get_state(authority).speech_reply.pending
      :sys.replace_state(authority, &invalidate(&1, unquote(stale)))
      answer(model, "Welcome.")
      hear(wire, sink, "Welcome.")
      state = :sys.get_state(authority)
      assert state.speech_reply.pending == []
      assert state.agent_turns == %{}
      refute_received {:test_agent_runtime_stream, _, _}
    end
  end

  defp invalidate(state, :retired),
    do:
      CallEngine.RoomAuthority.ConnectionLifecycle.release_speech_to_text("speech-caller", state)

  defp invalidate(state, :attachment),
    do: put_in(state.connections["speech-caller"].attachment, make_ref())

  defp invalidate(state, :activation),
    do: put_in(state.speech_to_speech_capability.activation_id, "replacement")

  defp invalidate(state, :epoch),
    do: put_in(state.speech_to_speech_capability.input_epoch, make_ref())

  defp invalidate(state, :held) do
    alias Vxpipe.CallEngine.RoomAuthority.SpeechToSpeech
    state |> SpeechToSpeech.hold(:transfer) |> SpeechToSpeech.release()
  end

  defp selected_room(fixture, mode \\ "wait_for_input", policy \\ %{save_transcripts: false}) do
    {wire, sink} =
      start_room(
        %{mode: mode},
        %{speech_to_text: %{provider: "morse_code", model: "morse"}},
        fixture,
        transcript_policy: :selected,
        media_policy: policy
      )

    assert_receive {:authority, authority}
    {wire, sink, authority}
  end

  defp recognize(authority, text) do
    {start, finish} = recognition(authority, text)
    send(authority, start)
    send(authority, finish)
    _ = :sys.get_state(authority)
  end

  defp recognition(authority, text) do
    alias Vxpipe.CallEngine.Capability.SpeechToText
    alias Vxpipe.CallEngine.Provider.SpeechToText.Signal
    stt = :sys.get_state(authority).connections["speech-caller"].speech_to_text.capability
    assert {:ok, %{allocation_generation: generation}} = SpeechToText.input_binding(stt)
    %{identity: identity, policy_revision: revision} = :sys.get_state(stt)

    start = %Signal{
      kind: :turn_started,
      provider_sequence: 1,
      allocation_generation: generation,
      turn_ref: make_ref(),
      provider_turn_index: 0,
      policy_revision: revision,
      text: ""
    }

    finish = %{start | kind: :turn_ended, provider_sequence: 2, text: text}
    {{:vxpipe_stt_signal, stt, identity, start}, {:vxpipe_stt_signal, stt, identity, finish}}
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

  defp start_room(opening, caller_options \\ %{}, fixture \\ :plain, opts \\ []) do
    plan = CallEngine.TestFishLiveRoom.plan(opening, caller_options, fixture, opts)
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
