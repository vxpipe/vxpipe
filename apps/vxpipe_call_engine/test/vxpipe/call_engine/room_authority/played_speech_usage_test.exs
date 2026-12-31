defmodule Vxpipe.CallEngine.RoomAuthority.PlayedSpeechUsageTest do
  use ExUnit.Case, async: false
  @moduletag :capture_log

  alias Vxpipe.CallEngine.TestPlayedSpeechRoom, as: PlayedRoom
  alias Vxpipe.CallEngine
  alias Vxpipe.CallEngine.Event.TextOutput

  test "a provider window already in the room queue survives an earlier hangup" do
    ctx = PlayedRoom.room()
    PlayedRoom.speak(ctx)
    assert_receive {:allocated, provider, _}, 1_000
    assert_receive {:clip_command, ^provider, {:audio, _}, from}, 1_000
    GenServer.reply(from, :ok)
    assert_receive {:clip_command, ^provider, :finish, _}, 1_000
    [entry] = :sys.get_state(ctx.authority).agent_clips
    :ok = :sys.suspend(ctx.authority)

    request =
      try do
        request =
          :gen_server.send_request(ctx.authority, {:hangup_call, ctx.opened.incarnation_id})

        window = {:vxpipe_sts_clip_window, entry.permit.key, 8, 21, "final-agent-window"}
        send(ctx.authority, window)
        send(ctx.authority, window)
        send(ctx.authority, {:vxpipe_sts_clip_window, make_ref(), 10, 99, "wrong"})
        request
      after
        :ok = :sys.resume(ctx.authority)
      end

    assert {:reply, :ok} = :gen_server.wait_response(request, 1_000)

    assert_receive {:test_archive_fact,
                    %{
                      kind: :usage_observed,
                      payload: %{
                        "capability" => "speech_to_text",
                        "measurement" => %{"unit" => "milliseconds", "quantity" => 21}
                      }
                    }},
                   1_000

    assert_receive {:test_archive_fact, %{kind: :agent_transcript_unavailable}}, 1_000

    refute_received {:test_archive_fact,
                     %{
                       kind: :usage_observed,
                       payload: %{
                         "capability" => "speech_to_text",
                         "measurement" => %{"unit" => "milliseconds"}
                       }
                     }}

    refute_received {:vxpipe_event, %TextOutput{}}
  end

  test "a completed attempt waiting its turn retains successful usage on forced shutdown" do
    ctx = PlayedRoom.room()
    PlayedRoom.speak(ctx)
    assert_receive {:allocated, first, _}, 1_000
    assert_receive {:clip_command, ^first, {:audio, _}, from}, 1_000
    GenServer.reply(from, :ok)
    assert_receive {:clip_command, ^first, :finish, _}, 1_000
    PlayedRoom.speak(ctx, 1)
    assert_receive {:allocated, second, _}, 1_000
    room = ctx.authority
    :erlang.trace(room, true, [:receive])
    PlayedRoom.complete(second, "Second!")

    assert_receive {:trace, ^room, :receive, {:vxpipe_sts_clip_result, _, _, {:ok, "Second!"}}},
                   1_000

    [_, entry] = :sys.get_state(room).agent_clips
    refute inspect(entry, limit: :infinity) =~ "Second!"
    id = entry.usage.attempt_id

    assert :ok =
             CallEngine.hangup_call(
               ctx.plan.tenant_id,
               ctx.plan.room_id,
               ctx.opened.incarnation_id
             )

    assert_receive {:test_archive_fact,
                    %{
                      kind: :usage_observed,
                      payload:
                        %{
                          "capability" => "speech_to_text",
                          "attempt_id" => ^id,
                          "outcome" => "succeeded"
                        } = terminal
                    }}
                   when not is_map_key(terminal, "measurement") and
                          not is_map_key(terminal, "source_sequence"),
                   1_000

    refute_received {:test_archive_fact,
                     %{
                       kind: :usage_observed,
                       payload: %{"attempt_id" => ^id, "outcome" => "cancelled"}
                     }}

    assert_receive {:test_archive_fact, %{kind: :agent_transcript_unavailable}}, 1_000
    assert_receive {:test_archive_fact, %{kind: :agent_transcript_unavailable}}, 1_000
    refute_received {:vxpipe_event, %TextOutput{}}
  end

  test "agent owner loss retires both jobs and their already accepted usage" do
    ctx = PlayedRoom.room()

    monitors =
      for sequence <- [0, 1] do
        PlayedRoom.speak(ctx, sequence)
        assert_receive {:allocated, provider, _}, 1_000
        assert_receive {:clip_command, ^provider, {:audio, _}, from}, 1_000
        GenServer.reply(from, :ok)
        assert_receive {:clip_command, ^provider, :finish, _}, 1_000
        Process.monitor(provider)
      end

    attempts = MapSet.new(:sys.get_state(ctx.authority).agent_clips, & &1.usage.attempt_id)
    assert MapSet.size(attempts) == 2
    Process.exit(ctx.capability, :kill)

    recorded =
      for monitor <- monitors do
        assert_receive {:DOWN, ^monitor, :process, _, _}, 1_000

        assert_receive {:test_archive_fact,
                        %{
                          kind: :usage_observed,
                          payload: %{
                            "capability" => "speech_to_text",
                            "attempt_id" => id,
                            "measurement" => %{"unit" => "samples", "quantity" => 320}
                          }
                        }},
                       1_000

        assert_receive {:test_archive_fact, %{kind: :agent_transcript_unavailable}}, 1_000
        id
      end

    assert MapSet.new(recorded) == attempts
    refute_received {:vxpipe_event, %TextOutput{}}
    refute_received {:test_archive_fact, %{kind: :agent_transcript_unavailable}}
  end

  test "a hold stops buffered input and cancels pending recognition before it can finish" do
    ctx = PlayedRoom.room()
    PlayedRoom.speak(ctx)
    assert_receive {:allocated, provider, _}, 1_000
    assert_receive {:clip_command, ^provider, {:audio, _}, _}, 1_000
    monitor = Process.monitor(provider)
    assert :ok = CallEngine.Capability.SpeechToSpeech.hold(ctx.capability)
    assert_receive {:DOWN, ^monitor, :process, ^provider, _}, 1_000

    assert_receive {:test_archive_fact,
                    %{kind: :agent_transcript_unavailable, payload: %{"reason" => "revoked"}}},
                   1_000

    assert :sys.get_state(ctx.authority).agent_clips == []
    refute_received {:vxpipe_event, %TextOutput{}}
    refute_received {:clip_command, ^provider, :finish, _}

    refute_received {:test_archive_fact,
                     %{kind: :usage_observed, payload: %{"capability" => "speech_to_text"}}}
  end

  test "removing the listener while the first chunk is blocked retires the recognizer" do
    ctx = PlayedRoom.room()
    PlayedRoom.speak(ctx)
    assert_receive {:allocated, provider, _}, 1_000
    assert_receive {:clip_command, ^provider, {:audio, _}, _}, 1_000
    monitor = Process.monitor(provider)
    authority = :sys.get_state(ctx.authority).media_policy_authority

    assert {:ok, _} =
             CallEngine.MediaPolicy.Authority.leave(authority, ctx.command.participant_id)

    assert_receive {:DOWN, ^monitor, :process, ^provider, _}, 1_000
    refute_received {:vxpipe_event, %TextOutput{}}
    refute_received {:clip_command, ^provider, :finish, _}
  end

  test "the agent's submitted samples are distinct from the provider window and STS" do
    ctx = PlayedRoom.room()
    PlayedRoom.speak(ctx)
    assert_receive {:allocated, provider, _}, 1_000
    assert_receive {:clip_command, ^provider, {:audio, _}, accept}, 1_000
    GenServer.reply(accept, :ok)
    assert_receive {:clip_command, ^provider, :finish, finish}, 1_000

    assert :ok =
             GenServer.call(
               provider,
               {:emit, :recognition_window,
                [audio_duration_ms: 21, provider_request_id: "agent-window"]}
             )

    fields = [
      turn_ref: make_ref(),
      text: "One.",
      endpointing: :provider_semantic,
      audio_duration_ms: 21
    ]

    assert :ok = GenServer.call(provider, {:emit, :turn_ended, fields})
    assert :ok = GenServer.call(provider, {:emit, :input_finished, []})
    GenServer.reply(finish, :ok)
    assert_receive {:vxpipe_event, %TextOutput{text: "One."}}, 1_000

    assert_receive {:test_archive_fact,
                    %{kind: :usage_observed, payload: %{"capability" => "speech_to_speech"}} = sts},
                   1_000

    assert_receive {:test_archive_fact,
                    %{
                      kind: :usage_observed,
                      payload: %{
                        "capability" => "speech_to_text",
                        "measurement" => %{
                          "unit" => "samples",
                          "quantity" => 320,
                          "component" => "submitted_audio_samples"
                        }
                      }
                    } = samples},
                   1_000

    assert_receive {:test_archive_fact,
                    %{
                      kind: :usage_observed,
                      payload: %{
                        "capability" => "speech_to_text",
                        "measurement" => %{
                          "unit" => "milliseconds",
                          "quantity" => 21,
                          "component" => "recognized_audio_duration"
                        }
                      }
                    } = window},
                   1_000

    assert samples.participant_id == ctx.agent.participant_id
    assert samples.activation_id == sts.activation_id
    assert samples.payload["attempt_id"] != sts.payload["attempt_id"]
    assert samples.payload["attempt_id"] == window.payload["attempt_id"]
    assert window.payload["provider"]["request_id"] == "agent-window"

    refute_received {:test_archive_fact,
                     %{
                       kind: :usage_observed,
                       payload: %{
                         "capability" => "speech_to_text",
                         "measurement" => %{"unit" => "samples"}
                       }
                     }}

    refute_received {:test_archive_fact,
                     %{
                       kind: :usage_observed,
                       payload: %{
                         "capability" => "speech_to_text",
                         "measurement" => %{"unit" => "milliseconds"}
                       }
                     }}
  end

  test "a provider duration reported on a final is counted once even if the final repeats" do
    ctx = PlayedRoom.room(:provider, %{save_transcripts: false})
    PlayedRoom.speak(ctx)
    assert_receive {:allocated, provider, _}, 1_000
    assert_receive {:clip_command, ^provider, {:audio, _}, accept}, 1_000
    GenServer.reply(accept, :ok)
    assert_receive {:clip_command, ^provider, :finish, finish}, 1_000

    fields = [
      turn_ref: make_ref(),
      text: "One.",
      endpointing: :provider_semantic,
      audio_duration_ms: 21,
      provider_request_id: "final-only"
    ]

    for _ <- 1..2, do: assert(:ok = GenServer.call(provider, {:emit, :turn_ended, fields}))
    assert :ok = GenServer.call(provider, {:emit, :input_finished, []})
    GenServer.reply(finish, :ok)
    assert_receive {:vxpipe_event, %TextOutput{text: "One."}}, 1_000

    assert_receive {:test_archive_fact,
                    %{
                      kind: :usage_observed,
                      payload: %{
                        "capability" => "speech_to_text",
                        "measurement" => %{
                          "unit" => "milliseconds",
                          "quantity" => 21,
                          "component" => "recognized_audio_duration"
                        }
                      }
                    } = duration},
                   1_000

    assert duration.payload["provider"]["request_id"] == "final-only"

    refute_received {:test_archive_fact,
                     %{
                       kind: :usage_observed,
                       payload: %{
                         "capability" => "speech_to_text",
                         "measurement" => %{"unit" => "characters"}
                       }
                     }}

    refute_received {:test_archive_fact,
                     %{
                       kind: :usage_observed,
                       payload: %{
                         "capability" => "speech_to_text",
                         "measurement" => %{"unit" => "milliseconds"}
                       }
                     }}

    refute_received {:test_archive_fact, %{kind: :text_output}}
  end

  test "an active saving grant allows a single character count for the final recognized text" do
    ctx = PlayedRoom.room(:provider, %{save_transcripts: true})
    PlayedRoom.speak(ctx)
    assert_receive {:allocated, provider, _}, 1_000
    PlayedRoom.complete(provider, "Hello, world!")
    assert_receive {:vxpipe_event, %TextOutput{text: "Hello, world!"}}, 1_000

    assert_receive {:test_archive_fact,
                    %{
                      kind: :usage_observed,
                      payload: %{
                        "capability" => "speech_to_text",
                        "measurement" => %{
                          "unit" => "characters",
                          "quantity" => 13,
                          "component" => "recognized_text_characters"
                        }
                      }
                    }},
                   1_000

    refute_received {:test_archive_fact,
                     %{
                       kind: :usage_observed,
                       payload: %{
                         "capability" => "speech_to_text",
                         "measurement" => %{"unit" => "characters"}
                       }
                     }}
  end

  test "revocation between a refused input and retry prevents the next provider call" do
    ctx = PlayedRoom.room()
    PlayedRoom.speak(ctx)
    assert_receive {:allocated, provider, _}, 1_000
    assert_receive {:clip_command, ^provider, {:audio, _}, refused}, 1_000
    monitor = Process.monitor(provider)
    [pending] = :sys.get_state(ctx.authority).agent_clips
    CallEngine.Speech.ClipPermit.revoke(pending.permit)
    GenServer.reply(refused, {:error, :busy})
    assert_receive {:DOWN, ^monitor, :process, ^provider, _}, 1_000
    refute_received {:clip_command, ^provider, _, _}

    refute_received {:test_archive_fact,
                     %{kind: :usage_observed, payload: %{"capability" => "speech_to_text"}}}
  end

  test "an API hangup seals a pending clip as unavailable after accounting for accepted samples" do
    ctx = PlayedRoom.room()
    PlayedRoom.speak(ctx)
    assert_receive {:allocated, provider, _}, 1_000
    assert_receive {:clip_command, ^provider, {:audio, _}, accepted}, 1_000
    GenServer.reply(accepted, :ok)
    assert_receive {:clip_command, ^provider, :finish, _}, 1_000
    monitor = Process.monitor(provider)

    assert :ok =
             CallEngine.hangup_call(
               ctx.plan.tenant_id,
               ctx.plan.room_id,
               ctx.opened.incarnation_id
             )

    assert_receive {:DOWN, ^monitor, :process, ^provider, _}, 1_000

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

    assert_receive {:test_archive_fact,
                    %{kind: :agent_transcript_unavailable, payload: %{"reason" => "cancelled"}} =
                      gap},
                   1_000

    assert samples.sequence < terminal.sequence
    assert terminal.sequence < gap.sequence
    refute_received {:vxpipe_event, %TextOutput{}}
  end

  test "a hold also revokes a result queued behind another output" do
    ctx = PlayedRoom.room()
    PlayedRoom.speak(ctx)
    assert_receive {:allocated, first, _}, 1_000
    first_monitor = Process.monitor(first)
    PlayedRoom.speak(ctx, 1)
    assert_receive {:allocated, second, _}, 1_000
    PlayedRoom.complete(second, "Must be withdrawn")
    assert :ok = CallEngine.Capability.SpeechToSpeech.hold(ctx.capability)
    assert_receive {:DOWN, ^first_monitor, :process, ^first, _}, 1_000
    assert_receive {:test_archive_fact, %{kind: :agent_transcript_unavailable}}, 1_000
    assert_receive {:test_archive_fact, %{kind: :agent_transcript_unavailable}}, 1_000
    assert :sys.get_state(ctx.authority).agent_clips == []
    refute_received {:vxpipe_event, %TextOutput{}}
  end
end
