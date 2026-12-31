defmodule Vxpipe.CallEngine.RoomAuthority.FinishSpeechTest do
  use ExUnit.Case, async: true
  alias Vxpipe.CallEngine.RoomAuthority.{State, UsageObservations}

  alias Vxpipe.CallEngine
  alias Vxpipe.CallEngine.TestPlayedSpeechRoom, as: PlayedRoom
  alias Vxpipe.CallEngine.Event.TextOutput

  @tag :played_speech
  test "ending a call does not wait on transcript permissions after revoking the job" do
    ctx = PlayedRoom.room()
    PlayedRoom.speak(ctx)
    assert_receive {:allocated, provider, _}, 1_000
    assert_receive {:clip_command, ^provider, {:audio, _}, accepted}, 1_000
    GenServer.reply(accepted, :ok)
    assert_receive {:clip_command, ^provider, :finish, _}, 1_000
    state = :sys.get_state(ctx.authority)
    tasks = start_supervised!({Task.Supervisor, []})
    policy_down = Process.monitor(state.media_policy_authority)
    :ok = :sys.suspend(state.media_policy_authority)

    try do
      task =
        Task.Supervisor.async(tasks, fn ->
          CallEngine.hangup_call(ctx.plan.tenant_id, ctx.plan.room_id, ctx.opened.incarnation_id)
        end)

      assert {:ok, :ok} = Task.yield(task, 500)
    after
      # The room may already have retired its policy owner.
      try do
        :sys.resume(state.media_policy_authority)
      catch
        :exit, _ -> :ok
      end
    end

    assert_receive {:test_archive_fact,
                    %{kind: :agent_transcript_unavailable, payload: %{"reason" => "cancelled"}}},
                   1_000

    assert_receive {:DOWN, ^policy_down, :process, _, _}, 1_000
    refute_received {:vxpipe_event, %TextOutput{}}
  end

  test "the room requests every attached recognizer before waiting for any reply" do
    observer = self()
    first = recognizer(:first, observer)
    second = recognizer(:second, observer)

    connections = %{
      "a" => %{speech_to_text: %{capability: first}},
      "b" => %{speech_to_text: %{capability: second}},
      "text" => %{speech_to_text: nil}
    }

    state = struct(State, connections: connections)

    owner =
      start_supervised!(
        {Task,
         fn ->
           send(self(), {:vxpipe_usage_observations, observer, []})
           result = UsageObservations.finish_speech(state)
           send(observer, {:finished, result})

           receive do
             {:vxpipe_usage_observations, ^observer, []} -> send(observer, :unrelated_preserved)
           end
         end}
      )

    assert_receive {:requested, ^first, ^owner}, 500
    assert_receive {:requested, ^second, ^owner}, 500
    refute_received {:finished, _}
    send(second, :reply)
    send(first, :reply)
    assert_receive {:finished, ^state}, 2_000
    assert_receive :unrelated_preserved, 2_000
  end

  defp recognizer(id, observer) do
    start_supervised!(
      {Task,
       fn ->
         receive do
           {:"$gen_call", {owner, _} = from, :finish_usage} ->
             send(observer, {:requested, self(), owner})

             receive do
               :reply -> GenServer.reply(from, :ok)
             end
         end
       end},
      id: id
    )
  end
end
