defmodule Vxpipe.Gateway.Dialer.Media do
  @moduledoc """
  One negotiated editor caller. Derive controls from the live attachment,
  independently of an agent handshake or browser playback acknowledgement.
  """
  alias Vxpipe.CallEngine
  alias Vxpipe.CallEngine.LiveInspection.Buffer
  alias Vxpipe.Gateway.Dialer.Keypad
  alias Vxpipe.Gateway.WebRTC.{Connection, ConnectionSupervisor}

  def accept(admission, offer, options) do
    transport = Keyword.get(options, :webrtc, [])

    ConnectionSupervisor.accept_offer(
      admission.session.session_id,
      offer,
      Keyword.put(transport, :dialer_proof, admission.proof)
    )
  rescue
    _ -> {:error, :media_failed}
  catch
    _, _ -> {:error, :media_failed}
  end

  def status(state) do
    binding = activation(state)
    media = if state.media == :connected and is_nil(binding), do: :connecting, else: state.media
    %{run: state.run, media: media, ready: state.ready, activation_id: binding}
  end

  def activation(%{media: :connected, admission: admission, connection: id, peer: peer})
      when is_pid(peer) do
    room = admission.room

    with {:ok, _, :ready} <- Connection.readiness(peer),
         {:ok, _, :ready} <- Connection.input_readiness(peer),
         {:ok, menu} <-
           CallEngine.dialer_activation(
             room.tenant_id,
             room.room_id,
             room.incarnation_id,
             admission.caller,
             id
           ) do
      menu
    else
      _ -> nil
    end
  catch
    :exit, _ -> nil
  end

  def activation(_), do: nil

  def press(state, command, check) do
    state = %{state | keys: reconcile(state)}
    attached = is_binary(activation(state))
    # Room and buffer reads can stall while a hangup commits. Reauthorize
    # after those reads and immediately before the first delivery.
    state = check.(state)

    delivery =
      if attached and state.media == :connected, do: deliver(state.admission, state.connection)

    {result, keys} = Keypad.press(state.keys, command, delivery)
    {:reply, result, %{state | keys: keys}}
  end

  def key_status(state, id) do
    keys = reconcile(state)
    {:reply, Keypad.status(keys, id), %{state | keys: keys}}
  end

  def reconcile(%{keys: %{pending: pending} = keys}) when map_size(pending) == 0, do: keys

  def reconcile(%{keys: keys, admission: %{buffer: buffer}}) do
    case Buffer.private_snapshot(buffer) do
      {:ok, snapshot} -> Keypad.reconcile(keys, snapshot.records)
      _ -> keys
    end
  end

  def reconcile(state), do: state.keys

  defp deliver(%{room: room, caller: caller}, connection) do
    fn event, key, menu ->
      CallEngine.keypad_input(room.tenant_id, room.room_id, room.incarnation_id, caller, key, %{
        source: :webrtc,
        connection_id: connection,
        event_id: event,
        expected_activation_id: menu
      })
    end
  end

  @doc false
  def signal?(live, expected, actual, bound, peer),
    do: live and expected == actual and (is_nil(bound) or bound == peer)
end
