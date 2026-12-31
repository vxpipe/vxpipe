defmodule Vxpipe.CallEngine.RoomAuthority.PlayedSpeechHistoryTest do
  use ExUnit.Case, async: false
  @moduletag :capture_log

  alias Vxpipe.CallEngine.TestPlayedSpeechRoom, as: PlayedRoom
  alias Vxpipe.CallEngine
  alias Vxpipe.CallEngine.Event.TextOutput

  setup do
    CallEngine.TestFishLiveRoom.install_model()
  end

  for {route, save?, caller?, history?} <- [
        {"archive", true, false, false},
        {"caller", false, true, false},
        {"assistant", false, false, true}
      ] do
    @tag :played_rights
    test "only the permitted #{route} receives the independent transcript" do
      routes =
        if unquote(save?),
          do: %{"caller" => ["assistant"]},
          else: %{"caller" => ["assistant"], "assistant" => [unquote(route)]}

      ctx =
        PlayedRoom.room(:agent, %{save_transcripts: unquote(save?), transcript_routes: routes})

      provider = PlayedRoom.answer_and_play(ctx)
      PlayedRoom.ask(ctx, 1, "Then what?")
      PlayedRoom.complete(provider, "Heard privately.")
      assert_receive {:test_agent_runtime_stream, _, request}, 2_000
      assert List.last(request.messages).content =~ "Then what?"
      spoken = Enum.filter(request.messages, &(&1.role == :assistant and is_binary(&1.content)))

      assert Enum.any?(spoken, &String.contains?(&1.content, "Heard privately.")) ==
               unquote(history?)

      refute Enum.any?(spoken, &String.contains?(&1.content, "Hello world."))

      assert :ok =
               CallEngine.hangup_call(
                 ctx.plan.tenant_id,
                 ctx.plan.room_id,
                 ctx.opened.incarnation_id
               )

      assert_receive {:test_archive_fact, %{kind: :archive_stream_closed}}, 2_000

      if unquote(caller?) do
        assert_receive {:vxpipe_event, %TextOutput{text: "Heard privately."}}, 1_000
      else
        refute_received {:vxpipe_event, %TextOutput{}}
      end

      if unquote(save?) do
        agent = ctx.agent.participant_id

        assert_received {:test_archive_fact,
                         %{
                           kind: :agent_output_generated,
                           participant_id: ^agent,
                           payload: %{"text" => "Heard privately."}
                         }}

        refute_received {:test_archive_fact, %{kind: :agent_output_generated}}

        assert_receive {:test_archive_fact,
                        %{
                          kind: :usage_observed,
                          payload: %{
                            "capability" => "speech_to_text",
                            "measurement" => %{"unit" => "characters", "quantity" => 16}
                          }
                        }},
                       1_000
      else
        refute_received {:test_archive_fact,
                         %{
                           kind: :agent_output_generated,
                           payload: %{"text" => "Heard privately."}
                         }}

        refute_received {:test_archive_fact,
                         %{
                           kind: :usage_observed,
                           payload: %{
                             "capability" => "speech_to_text",
                             "measurement" => %{"unit" => "characters"}
                           }
                         }}
      end
    end
  end

  test "an expired clip admits the next question once without generated words" do
    ctx = PlayedRoom.room(:agent)
    provider = PlayedRoom.answer_and_play(ctx)
    monitor = Process.monitor(provider)
    [pending] = :sys.get_state(ctx.authority).agent_clips
    PlayedRoom.ask(ctx, 1, "Try again?")

    assert_receive {:vxpipe_event,
                    %CallEngine.Event.ParticipantTranscription{text: "Try again?", final: true}},
                   1_000

    refute_receive {:test_agent_runtime_stream, _, _}, 100
    send(ctx.authority, {:vxpipe_sts_clip_expired, pending.grant.ref})
    assert_receive {:DOWN, ^monitor, :process, ^provider, _}, 1_000
    assert_receive {:test_agent_runtime_stream, _, request}, 2_000
    assert List.last(request.messages).content =~ "Try again?"

    refute Enum.any?(
             request.messages,
             &(&1.role == :assistant and is_binary(&1.content) and
                 String.contains?(&1.content, "Hello world."))
           )

    send(
      ctx.authority,
      {:vxpipe_sts_clip_result, ctx.capability, pending.grant.ref, {:ok, "Late"}}
    )

    state = :sys.get_state(ctx.authority)
    assert state.agent_clips == []
    _ = :sys.get_state(GenServer.whereis(state.text_capability.pid))
    refute_receive {:test_agent_runtime_stream, _, _}, 100
    refute_received {:vxpipe_event, %TextOutput{}}
  end

  test "an unsolicited native receipt cannot settle a clip-backed reply" do
    ctx = PlayedRoom.room(:agent)
    provider = PlayedRoom.answer_and_play(ctx)
    [pending] = :sys.get_state(ctx.authority).agent_clips
    ref = pending.turn.provider_turn
    send(ctx.authority, {:vxpipe_sts_llm_receipt, ctx.capability, ref, "Hello world.", 20})
    assert :sys.get_state(ctx.authority).speech_reply.ref == ref
    PlayedRoom.complete(provider, "Different.")
    assert_receive {:vxpipe_event, %TextOutput{text: "Different."}}, 1_000
    refute_received {:vxpipe_event, %TextOutput{}}
  end
end
