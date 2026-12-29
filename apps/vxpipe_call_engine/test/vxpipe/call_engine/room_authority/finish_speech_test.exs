defmodule Vxpipe.CallEngine.RoomAuthority.FinishSpeechTest do
  use ExUnit.Case, async: true
  alias Vxpipe.CallEngine.RoomAuthority.{State, UsageObservations}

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
