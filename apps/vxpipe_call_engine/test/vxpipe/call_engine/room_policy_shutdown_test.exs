defmodule Vxpipe.CallEngine.RoomPolicyShutdownTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine
  alias Vxpipe.CallEngine.MediaPolicy.Authority
  alias Vxpipe.CallEngine.{CallVariablesFixture, RoomMixer, TestCallStartup, TranscriptRouter}

  test "an API hangup stops room media policy without reporting the mixer or router as lost" do
    plan = CallVariablesFixture.resolved_plan()
    assert {:ok, room} = TestCallStartup.start_call(plan)

    policy = Authority.whereis(room.incarnation_id)
    mixer = RoomMixer.whereis(room.incarnation_id)
    router = TranscriptRouter.whereis(room.incarnation_id)
    watches = for pid <- [policy, mixer, router], do: {pid, Process.monitor(pid)}

    # Let the observer handle an enforcer exit promptly, even if its own
    # shutdown signal would otherwise arrive before it gets scheduled.
    state =
      :sys.replace_state(policy, fn state ->
        Process.flag(:priority, :high)
        state
      end)

    assert Map.has_key?(state.enforcers, mixer)
    assert Map.has_key?(state.enforcers, router)
    assert :ok = CallEngine.hangup_call(plan.tenant_id, plan.room_id, room.incarnation_id)

    for {pid, monitor} <- watches do
      assert_receive {:DOWN, ^monitor, :process, ^pid, reason}, 2_000
      assert reason == :shutdown
    end
  end
end
