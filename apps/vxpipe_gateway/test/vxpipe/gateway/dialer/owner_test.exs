defmodule Vxpipe.Gateway.Dialer.OwnerTest do
  use ExUnit.Case, async: true

  alias Vxpipe.Gateway.Dialer.Owner

  test "a caller detach reported by the room before the offer result keeps the media outcome" do
    assert loss(:negotiating, :caller_disconnected) == :media_failed
    assert loss(:connecting, :caller_disconnected) == :disconnected
    assert loss(:connected, :caller_disconnected) == :disconnected
    assert loss(:negotiating, :entry_start_failed) == :failed
  end

  test "temporary loss is reversible only from the same authenticated peer" do
    proof = make_ref()
    peer = self()

    state = %{
      media: :connected,
      run: %{state: :active},
      admission: %{proof: proof},
      peer: peer,
      connection: "current"
    }

    signal = fn state, ref, id, event ->
      {:noreply, result} = Owner.handle_info({:dialer_media, ref, peer, id, event}, state)
      result
    end

    interrupted = signal.(state, proof, "current", :disconnected)
    assert interrupted == %{state | media: :interrupted}
    assert interrupted == signal.(interrupted, proof, "stale", :connected)
    assert interrupted == signal.(interrupted, make_ref(), "current", :connected)
    assert state == signal.(interrupted, proof, "current", :connected)
    ended = %{state | media: :ended, run: %{state: :ended}}
    assert ended == signal.(ended, proof, "current", :connected)
  end

  defp loss(media, reason) do
    authority = make_ref()

    state = %{
      media: media,
      admission: nil,
      run: %{id: "pending", state: :active, reason: nil},
      scope: nil,
      options: [dialer_repository: nil],
      task: nil,
      ready: false,
      offer_from: nil,
      monitors: %{authority => :authority, make_ref() => :tree}
    }

    event = {:DOWN, authority, :process, self(), {:shutdown, {:startup_failure, reason}}}
    assert {:noreply, %{media: :stopping, run: run}} = Owner.handle_info(event, state)
    run.reason
  end
end
