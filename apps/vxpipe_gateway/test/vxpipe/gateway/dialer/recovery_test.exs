defmodule Vxpipe.Gateway.Dialer.RecoveryTest do
  use ExUnit.Case, async: false

  alias Vxpipe.Gateway.{Dialer, TestDialerPeer}

  test "a dead owner cannot receive a request or a cleanup while deregistration is pending" do
    run = %{id: "prepared", run_id: make_ref(), room_id: nil}
    caller = self()

    owner =
      start_supervised!(
        {Task,
         fn ->
           {:ok, partition} = Registry.register(Dialer.Registry, run.run_id, nil)
           send(caller, {:registered, partition})

           receive do
             :finish -> :ok
           end
         end}
      )

    ref = Process.monitor(owner)
    assert_receive {:registered, partition}

    TestDialerPeer.hold(partition, fn ->
      send(owner, :finish)
      assert_receive {:DOWN, ^ref, :process, ^owner, :normal}
      assert {:error, :owner_lost} = Dialer.local(run.run_id, :status)
      assert :retired = Dialer.reap(run)
    end)
  end
end
