defmodule Vxpipe.Gateway.Telephony.SIP.OwnerPlayoutTest do
  use ExUnit.Case, async: true

  alias Vxpipe.Gateway.Telephony.SIP.{G722, Owner, RTCP, RTP}

  setup do
    owner = self()
    leg = start_supervised!({Task, fn -> receive_media(owner) end})
    %{leg: leg}
  end

  for codec <- [:pcmu, :g722] do
    test "a ready reply behind the playout timer frees the slot for #{codec}", %{leg: leg} do
      state = playout(stream(leg, unquote(codec)), 1)
      assert_receive {:media, from, %{sequence_number: 1}}
      send(self(), {:playout, System.monotonic_time(:millisecond)})
      GenServer.reply(from, :ok)
      assert_receive {:playout, deadline}

      next = playout(state, 2, state.source_epoch, deadline)
      assert_receive {:media, {owner, _}, %{sequence_number: 2, media: audio}}
      assert owner == self()
      assert audio.timestamp == 20
      assert audio.source_epoch == state.source_epoch
      assert next.media_request != state.media_request
    end
  end

  test "a different completed request cannot free the slot and the real reply still works", %{
    leg: leg
  } do
    state = playout(stream(leg, :pcmu), 1)
    assert_receive {:media, from, _}

    other = :gen_server.send_request(leg, {:event, :other})
    assert_receive {:media, other_from, :other}
    GenServer.reply(other_from, :ok)

    next = playout(state, 2)
    assert next.media_request == state.media_request
    assert {:reply, :ok} = :gen_server.wait_response(other, 0)
    GenServer.reply(from, :ok)
    assert_receive response
    assert {:noreply, %{media_request: nil} = released} = Owner.handle_info(response, next)

    _ = playout(released, 3)
    assert_receive {:media, _, %{sequence_number: 3}}
    refute_received {:media, _, %{sequence_number: 2}}
  end

  test "a failed response clears the request without sending the current packet", %{leg: leg} do
    state = playout(stream(leg, :pcmu), 1)
    assert_receive {:media, from, _}
    GenServer.reply(from, {:error, :media_unavailable})

    assert %{media_request: nil} = next = playout(state, 2)
    _ = playout(next, 3)
    assert_receive {:media, _, %{sequence_number: 3}}
    refute_received {:media, _, %{sequence_number: 2}}
  end

  test "taking a reply leaves a queued hold in order and cannot revive held or stale audio", %{
    leg: leg
  } do
    state = playout(stream(leg, :pcmu), 1)
    assert_receive {:media, from, _}
    token = make_ref()
    epoch = make_ref()
    now = System.monotonic_time(:millisecond)
    scope = %{token: token, deadline_ms: now + 2000, reply_to: self(), active_epoch: epoch}
    send(self(), {:playout, now})
    send(self(), {:vxpipe_sts_source_hold, scope})
    GenServer.reply(from, :ok)

    assert_receive {:playout, deadline}
    sent = playout(state, 2, state.source_epoch, deadline)
    assert_receive {:vxpipe_sts_source_hold, ^scope} = hold
    assert {:noreply, held} = Owner.handle_info(hold, sent)
    assert_receive {:vxpipe_sts_source_hold_ack, ^token, {:ok, receipt}}
    assert receipt.old_epoch == state.source_epoch
    assert_receive {:media, from, %{sequence_number: 2, media: audio}}
    assert audio.source_epoch == receipt.old_epoch
    GenServer.reply(from, :ok)
    assert %{media_request: nil} = next = playout(held, 3)

    assert {:noreply, active} = Owner.handle_info({:vxpipe_sts_source_arm, scope}, next)
    assert_receive {:vxpipe_sts_source_arm_ack, ^token, {:ok, ^epoch}}
    sent = playout(active, 4)
    assert_receive {:media, from, %{sequence_number: 4}}
    GenServer.reply(from, :ok)
    assert %{media_request: nil} = next = playout(sent, 5, receipt.old_epoch)
    _ = playout(next, 6)
    assert_receive {:media, _, %{sequence_number: 6, media: %{source_epoch: ^epoch}}}
    refute_received {:media, _, _}
  end

  defp receive_media(owner) do
    receive do
      {:"$gen_call", from, {:event, event}} ->
        send(owner, {:media, from, event})
        receive_media(owner)
    end
  end

  defp stream(leg, codec) do
    port =
      if codec == :g722 do
        {:ok, port} = G722.open()
        port
      end

    %{
      attempt: "attempt",
      binding: %{
        provider: :telnyx,
        leg: leg,
        provider_connection_id: "sip",
        client_state_leg_id: "leg"
      },
      rtp: RTP.new(%{ip: {127, 0, 0, 1}, port: 18000, codec: codec}),
      codec_port: port,
      entry: nil,
      ending: false,
      media_request: nil,
      queue: %{},
      queue_limit: 8,
      source_epoch: make_ref(),
      source_gate: nil,
      stats: RTCP.new(),
      stream_id: "stream"
    }
  end

  defp playout(state, seq), do: playout(state, seq, state.source_epoch)

  defp playout(state, seq, epoch, deadline \\ System.monotonic_time(:millisecond)) do
    peer = state.rtp.peer

    raw =
      ExRTP.Packet.new(<<0::1280>>,
        payload_type: state.rtp.pt,
        ssrc: 1,
        sequence_number: seq,
        timestamp: seq * 160
      )
      |> ExRTP.Packet.encode()

    item = {{peer.ip, peer.port}, raw, System.monotonic_time(:microsecond), epoch}
    {:noreply, next} = Owner.handle_info({:playout, deadline}, %{state | queue: %{seq => item}})
    next
  end
end
