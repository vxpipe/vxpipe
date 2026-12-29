defmodule Vxpipe.Gateway.WebRTC.DialerMediaTest do
  use ExUnit.Case, async: true
  alias Vxpipe.CallEngine.ConnectionAttachment
  alias Vxpipe.CallEngine.Event.ParticipantTranscription
  alias Vxpipe.Gateway.WebRTC.Connection

  setup do
    proof = make_ref()
    room = make_ref()

    state = %{
      peer_connection: self(),
      rtvi_channel_ref: make_ref(),
      room_monitor: room,
      session: %{
        tenant_id: "tenant",
        room_id: "room",
        incarnation_id: "incarnation",
        dialer: {self(), proof}
      },
      call_ready?: false,
      pending_client_ready: nil,
      connection_id: "conn",
      attachment: %ConnectionAttachment{admission: :main, room_monitor: room, media_ingress: nil}
    }

    %{state: state, proof: proof}
  end

  test "a dialer keeps the exact RTVI handshake and no transcript or progress side channel", %{
    state: state,
    proof: proof
  } do
    channel = state.rtvi_channel_ref

    event =
      struct(
        ParticipantTranscription,
        Map.merge(state.session, %{
          id: "e",
          text: "private briefing",
          final: true,
          occurred_at: DateTime.utc_now(),
          participant_id: "staff",
          connection_id: "staff-connection"
        })
      )

    assert {:noreply, ^state} = Connection.handle_info({:vxpipe_event, event}, state)
    progress = %{destination: "support", phase: :failed, blockers: [], reason: :timeout}

    assert {:noreply, ^state} =
             Connection.handle_info({:vxpipe_transfer_progress, "attempt", progress}, state)

    refute_received {:"$gen_cast", {:send_data, _, _, _}}

    message =
      JSON.encode!(%{
        label: "rtvi-ai",
        type: "client-ready",
        id: "request",
        data: %{version: "2.0.0"}
      })

    assert {:noreply, waiting} =
             Connection.handle_info({:ex_webrtc, self(), {:data, channel, message}}, state)

    refute_received {:"$gen_cast", {:send_data, _, _, _}}

    assert {:noreply, _} =
             Connection.handle_info({:vxpipe_call_ready, state.room_monitor}, waiting)

    assert_receive {:"$gen_cast", {:send_data, ^channel, :string, payload}}
    assert %{"id" => "request", "type" => "bot-ready"} = JSON.decode!(payload)
    assert_receive {:dialer_media, ^proof, _, "conn", :ready}

    ordinary = put_in(state.session.dialer, nil)
    assert {:noreply, ^ordinary} = Connection.handle_info({:vxpipe_event, event}, ordinary)
    assert_receive {:"$gen_cast", {:send_data, ^channel, :string, transcript}}
    assert %{"type" => "user-transcription"} = JSON.decode!(transcript)
  end

  test "the exact WebRTC peer controls transport independently from agent readiness", %{
    state: state,
    proof: proof
  } do
    for status <- [:connected, :disconnected, :connected] do
      assert {:noreply, ^state} =
               Connection.handle_info(
                 {:ex_webrtc, self(), {:connection_state_change, status}},
                 state
               )

      assert_receive {:dialer_media, ^proof, sender, "conn", ^status}
      assert sender == self()
    end

    for reason <- [:closed, :failed] do
      assert {:stop, :shutdown, ^state} =
               Connection.handle_info(
                 {:ex_webrtc, self(), {:connection_state_change, reason}},
                 state
               )

      assert_receive {:dialer_media, ^proof, _, "conn", ^reason}
    end
  end

  test "ordinary signaling cannot patch a private peer", %{state: state} do
    assert {:reply, {:error, :connection_not_found}, ^state} =
             Connection.handle_call({:add_ice_candidates, []}, nil, state)
  end
end
