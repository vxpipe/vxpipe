defmodule Vxpipe.Gateway.WebRTC.Connection.RTVIOutput do
  @moduledoc "Encodes authorized room events and projects spoken turns for one WebRTC data channel."

  alias ExWebRTC.PeerConnection
  alias Vxpipe.Gateway.RTVI.{Codec, ToolProjection, TurnState}

  def transfer_progress(attempt_id, progress, state) do
    send_encoded(Codec.encode_transfer_progress(attempt_id, progress), state)
  end

  def send_event(event, state) do
    with channel_ref when not is_nil(channel_ref) <- state.rtvi_channel_ref,
         {:ok, message} <- Codec.encode_event(event) do
      :ok = PeerConnection.send_data(state.peer_connection, channel_ref, message)
    end
  end

  def send_tool(event, state) do
    with channel_ref when not is_nil(channel_ref) <- state.rtvi_channel_ref,
         {:ok, message} <- ToolProjection.encode(event, state.session.tool_visibility) do
      :ok = PeerConnection.send_data(state.peer_connection, channel_ref, message)
    end
  end

  def project_turn(event, state) do
    {rtvi_turn_state, actions} = TurnState.project(state.rtvi_turn_state, event)
    state = %{state | rtvi_turn_state: rtvi_turn_state}
    Enum.each(actions, &send_turn_action(&1, state))
    state
  end

  defp send_turn_action({:event, event}, state), do: send_event(event, state)

  defp send_turn_action({:spoken_progress, output, event_id, status}, state) do
    send_encoded(Codec.encode_spoken_progress(output, event_id, status), state)
  end

  defp send_turn_action({:interruption_context, event}, state) do
    send_encoded(Codec.encode_interruption_context(event), state)
  end

  defp send_encoded(encoded, state) do
    with channel_ref when not is_nil(channel_ref) <- state.rtvi_channel_ref,
         {:ok, message} <- encoded do
      :ok = PeerConnection.send_data(state.peer_connection, channel_ref, message)
    end
  end
end
