defmodule Vxpipe.CallEngine.RoomAuthority.AgentClipsTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Archive.Recorder
  alias Vxpipe.CallEngine.RoomAuthority.SpeechToSpeech.{AgentClips, ClipUsage, PendingClip}
  alias Vxpipe.CallEngine.RoomAuthority.State
  alias Vxpipe.CallEngine.Speech.{ClipGrant, ClipPermit}
  alias Vxpipe.CallEngine.Usage.ProviderContext

  setup do
    {:ok, provider} = ProviderContext.new(name: "google", model: "test-buffered")

    state =
      struct(State,
        archive_recorder: %Recorder{port: nil, participant_activations: %{}},
        snapshot: %{tenant_id: "tenant", room_id: "room", incarnation_id: "incarnation"},
        speech_to_speech_runtime: %{
          participant_id: "agent",
          activation_id: "first",
          call_id: "call",
          agent_transcription: %{usage_provider: provider}
        },
        speech_to_speech_capability: %{pid: self()}
      )

    %{state: state, first: pending(state), second: pending(state)}
  end

  test "a reseed waits only for the turns that preceded it", ctx do
    ref = make_ref()
    state = AgentClips.history_barrier(%{ctx.state | agent_clips: [ctx.first]}, self(), ref)
    stale = start_supervised!({Agent, fn -> :stale end})
    assert ^state = AgentClips.history_barrier(state, stale, make_ref())
    refute_received {:vxpipe_sts_reseed_room_ready, _, _}
    state = %{state | agent_clips: [ctx.first, ctx.second]}
    state = AgentClips.expire(state, ctx.first.grant.ref)
    assert_received {:vxpipe_sts_reseed_room_ready, _, ^ref}
    assert state.agent_clips == [ctx.second]
    assert is_nil(state.clip_history_barrier)
    assert ^state = AgentClips.result(state, self(), ctx.first.grant.ref, {:ok, "Late"})
    refute_received {:vxpipe_sts_reseed_room_ready, _, _}
  end

  test "one owner can settle a queued result once and retiring cancels both grants", ctx do
    state = %{ctx.state | agent_clips: [ctx.first, ctx.second]}
    other = start_supervised!({Agent, fn -> :other end})
    ref = ctx.second.grant.ref
    assert ^state = AgentClips.result(state, other, ref, {:ok, "Wrong agent"})
    state = AgentClips.result(state, self(), ref, {:ok, "Private second"})
    assert ^state = AgentClips.result(state, self(), ref, {:ok, "Repeated"})
    refute inspect(state.agent_clips, limit: :infinity) =~ "Private second"
    refute_received {:vxpipe_sts_clip_settled, _, _}
    closed = AgentClips.abort(state)
    assert closed.agent_clips == []

    for entry <- [ctx.first, ctx.second] do
      key = entry.grant.ref
      assert_received {:vxpipe_sts_clip_settled, _, ^key}
      refute ClipPermit.active?(entry.permit)
    end

    refute_received {:vxpipe_sts_clip_settled, _, _}
    assert ^closed = AgentClips.abort(closed)
  end

  test "a later result cannot pass a reconnect marker between two outputs", ctx do
    ref = make_ref()
    first = ctx.first.grant.ref
    second = ctx.second.grant.ref
    state = AgentClips.history_barrier(%{ctx.state | agent_clips: [ctx.first]}, self(), ref)
    state = %{state | agent_clips: [ctx.first, ctx.second]}
    state = AgentClips.result(state, self(), second, {:error, :revoked})
    refute ClipPermit.active?(ctx.second.permit)
    assert ClipPermit.active?(ctx.first.permit)
    state = AgentClips.result(state, self(), first, {:error, :revoked})
    assert state.agent_clips == []
    assert_received {:vxpipe_sts_clip_settled, _, ^first}
    assert_received next
    assert {:vxpipe_sts_reseed_room_ready, _, ^ref} = next
    assert_received {:vxpipe_sts_clip_settled, _, ^second}
  end

  test "a later cancellation in flight cannot delay an earlier reconnect", ctx do
    ref = make_ref()
    state = AgentClips.history_barrier(%{ctx.state | agent_clips: [ctx.first]}, self(), ref)
    state = %{state | agent_clips: [ctx.first, ctx.second]}
    input = block_input(ctx.second.permit)
    state = AgentClips.result(state, self(), ctx.second.grant.ref, {:error, :revoked})
    state = AgentClips.result(state, self(), ctx.first.grant.ref, {:error, :revoked})
    assert_received {:vxpipe_sts_reseed_room_ready, _, ^ref}
    assert [remaining] = state.agent_clips
    assert remaining.grant == ctx.second.grant
    send(input, :accept)
  end

  test "overload releases ordered gaps without discarding in-flight samples", ctx do
    input = block_input(ctx.first.permit)
    recorder = %{ctx.state.archive_recorder | dialer_usage: {self(), ~U[2027-01-01 00:00:00Z]}}
    cap = %{pid: self(), participant_id: "agent"}

    state = %{
      ctx.state
      | archive_recorder: recorder,
        agent_clips: [ctx.first, ctx.second],
        speech_to_speech_capability: cap
    }

    state = AgentClips.result(state, self(), ctx.second.grant.ref, {:error, :revoked})

    state =
      Enum.reduce(1..20, state, fn seq, state ->
        key = make_ref()

        turn =
          Map.merge(ctx.first.turn, %{
            provider_turn: key,
            source_sequence: seq,
            text_published?: false
          })

        state = %{state | sts_turns: %{key => turn}}
        AgentClips.skip(state, self(), key, seq, :capacity)
      end)

    first = ctx.first.grant.ref
    second = ctx.second.grant.ref
    assert_received {:vxpipe_sts_clip_settled, _, ^first}
    assert_received {:vxpipe_sts_clip_settled, _, ^second}
    refute_received {:dialer_usage, _, _}
    send(input, :accept)
    assert_receive {:vxpipe_sts_clip_released, key}, 1_000
    state = AgentClips.released(state, key)
    assert state.agent_clips == []
    assert_received {:dialer_usage, _, [_, samples, terminal]}
    assert samples.measurement.unit == :samples
    assert samples.measurement.quantity == 2
    assert terminal.outcome == :cancelled
    refute_received {:vxpipe_sts_clip_settled, _, _}
  end

  defp block_input(permit) do
    observer = self()
    supervisor = start_supervised!({Task.Supervisor, []})

    {:ok, pid} =
      Task.Supervisor.start_child(supervisor, fn ->
        ClipPermit.deliver(permit, <<1, 0, 2, 0>>, fn ->
          send(observer, {:delivering, self()})

          receive do
            :accept -> :ok
          end
        end)
      end)

    assert_receive {:delivering, ^pid}, 1_000
    pid
  end

  defp pending(state) do
    grant = ClipGrant.new(%{}, 20)

    turn = %{
      agent_id: "agent",
      activation_id: "first",
      connection_id: "call",
      command_id: "command",
      correlation_id: "correlation",
      provider_turn: make_ref()
    }

    %PendingClip{
      owner: self(),
      grant: grant,
      permit: ClipPermit.new(grant, self()),
      usage: ClipUsage.new(state),
      timer: make_ref(),
      turn: turn
    }
  end
end
