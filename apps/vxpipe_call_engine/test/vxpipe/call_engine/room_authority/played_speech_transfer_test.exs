defmodule Vxpipe.CallEngine.RoomAuthority.PlayedSpeechTransferTest do
  use ExUnit.Case, async: false
  @moduletag :capture_log

  alias Vxpipe.CallEngine.TestPlayedSpeechRoom, as: PlayedRoom
  alias Vxpipe.CallEngine.Capability.SpeechToSpeech.Tree
  alias Vxpipe.CallEngine
  alias Vxpipe.CallEngine.Event.TextOutput

  test "a transferred speech agent starts no idle job and settles its own played turn" do
    ctx = PlayedRoom.room(:transfer)
    PlayedRoom.speak(ctx)
    assert_receive {:allocated, source, _}, 1_000
    assert_receive {:clip_command, ^source, {:audio, _}, from}, 1_000
    GenServer.reply(from, :ok)
    assert_receive {:clip_command, ^source, :finish, _}, 1_000
    [pending] = :sys.get_state(ctx.authority).agent_clips
    first = Process.monitor(source)
    previous = Process.monitor(ctx.capability)
    {provider, wire, attempt} = PlayedRoom.begin_transfer(ctx)
    send(provider, {:accepted, wire})
    assert_receive {:DOWN, ^first, :process, ^source, _}, 2_000
    assert_receive {:DOWN, ^previous, :process, _, _}, 2_000
    assert_receive {:test_archive_fact, %{kind: :agent_transcript_unavailable}}, 1_000

    assert_receive {:vxpipe_transfer_progress, ^attempt,
                    %{phase: :completed, destination: "billing"}},
                   2_000

    state = :sys.get_state(ctx.authority)
    dest = ctx.plan.participants["billing"]
    assert state.speech_to_speech_runtime.participant_id == dest.participant_id
    cap = state.speech_to_speech_capability.pid
    assert %{active: 0} = DynamicSupervisor.count_children(Tree.clip_jobs(cap))
    refute_received {:allocated, _, _}

    next = %{
      ctx
      | capability: cap,
        provider: provider,
        agent: dest,
        attachment: CallEngine.TestTransferConnection.attachment(ctx.command)
    }

    PlayedRoom.speak(next, 1)
    assert_receive {:allocated, second, _}, 1_000
    reject_stale_result(ctx, pending.grant.ref)
    PlayedRoom.complete(second, "Billing.")
    assert_receive {:vxpipe_event, %TextOutput{participant_id: agent, text: "Billing."}}, 1_000
    assert agent == dest.participant_id

    assert_receive {:test_archive_fact,
                    %{
                      kind: :usage_observed,
                      participant_id: ^agent,
                      payload: %{
                        "capability" => "speech_to_text",
                        "measurement" => %{"unit" => "samples", "quantity" => 320}
                      }
                    }},
                   1_000
  end

  test "a failed destination resumes the source on a new permission interval with no idle job" do
    ctx = PlayedRoom.room(:transfer)
    before = :sys.get_state(ctx.authority).speech_to_speech_capability
    PlayedRoom.speak(ctx)
    assert_receive {:allocated, old, _}, 1_000
    monitor_old = Process.monitor(old)
    [pending] = :sys.get_state(ctx.authority).agent_clips
    {provider, _wire, attempt} = PlayedRoom.begin_transfer(ctx)
    monitor = Process.monitor(provider)
    Process.exit(provider, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^provider, _}, 2_000

    assert_receive {:vxpipe_transfer_progress, ^attempt,
                    %{phase: :recovered, destination: "billing"}},
                   4_000

    assert_receive {:DOWN, ^monitor_old, :process, ^old, _}, 1_000
    now = :sys.get_state(ctx.authority).speech_to_speech_capability
    assert now.pid == ctx.capability
    refute now.input_epoch == before.input_epoch
    assert %{active: 0} = DynamicSupervisor.count_children(Tree.clip_jobs(now.pid))
    refute_received {:allocated, _, _}

    PlayedRoom.speak(
      %{ctx | attachment: CallEngine.TestTransferConnection.attachment(ctx.command)},
      1
    )

    assert_receive {:allocated, stt, _}, 1_000
    reject_stale_result(ctx, pending.grant.ref)
    PlayedRoom.complete(stt, "Resumed.")
    assert_receive {:vxpipe_event, %TextOutput{participant_id: agent, text: "Resumed."}}, 1_000
    assert agent == ctx.agent.participant_id
  end

  test "returning to the original agent allocates a fresh transcription owner" do
    ctx = PlayedRoom.room(:transfer)
    before = :sys.get_state(ctx.authority).speech_to_speech_capability
    PlayedRoom.speak(ctx)
    assert_receive {:allocated, old, _}, 1_000
    monitor_old = Process.monitor(old)
    [pending] = :sys.get_state(ctx.authority).agent_clips
    {provider, wire, attempt} = PlayedRoom.begin_transfer(ctx)
    send(provider, {:accepted, wire})

    assert_receive {:vxpipe_transfer_progress, ^attempt,
                    %{phase: :completed, destination: "billing"}},
                   3_000

    {back, wire, attempt} = PlayedRoom.begin_transfer(ctx, "7")
    send(back, {:accepted, wire})

    assert_receive {:vxpipe_transfer_progress, ^attempt,
                    %{phase: :completed, destination: "assistant"}},
                   3_000

    assert_receive {:DOWN, ^monitor_old, :process, ^old, _}, 1_000
    now = :sys.get_state(ctx.authority).speech_to_speech_capability
    refute now.pid == before.pid
    refute now.activation_id == before.activation_id
    assert %{active: 0} = DynamicSupervisor.count_children(Tree.clip_jobs(now.pid))
    refute_received {:allocated, _, _}

    current = %{
      ctx
      | capability: now.pid,
        provider: back,
        attachment: CallEngine.TestTransferConnection.attachment(ctx.command)
    }

    PlayedRoom.speak(current, 1)
    assert_receive {:allocated, stt, _}, 1_000
    reject_stale_result(ctx, pending.grant.ref)
    PlayedRoom.complete(stt, "New activation.")

    assert_receive {:vxpipe_event, %TextOutput{participant_id: agent, text: "New activation."}},
                   1_000

    assert agent == ctx.agent.participant_id
  end

  defp reject_stale_result(ctx, old_ref) do
    [current] = :sys.get_state(ctx.authority).agent_clips
    refute current.grant.ref == old_ref
    send(ctx.authority, {:vxpipe_sts_clip_result, ctx.capability, old_ref, {:ok, "Old answer"}})

    if current.owner != ctx.capability do
      send(
        ctx.authority,
        {:vxpipe_sts_clip_result, ctx.capability, current.grant.ref, {:ok, "Old answer"}}
      )
    end

    ref = current.grant.ref
    assert [%{grant: %{ref: ^ref}, status: :pending}] = :sys.get_state(ctx.authority).agent_clips
    refute_received {:vxpipe_event, %TextOutput{text: "Old answer"}}
  end
end
