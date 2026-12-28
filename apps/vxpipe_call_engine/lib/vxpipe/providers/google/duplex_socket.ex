defmodule Vxpipe.Providers.Google.DuplexSocket do
  @moduledoc false
  alias Vxpipe.CallEngine.Speech.Socket
  alias Vxpipe.Providers.Google.LiveInteractions
  @behaviour Socket

  def start_link(options) do
    Socket.start_link(Keyword.put(options, :connect_mode, :deferred), __MODULE__, %{
      owner: Keyword.fetch!(options, :owner),
      shutdown_payload: nil
    })
  end

  def send_control(pid, json) do
    if json == LiveInteractions.complete(),
      do: Socket.send_frame(pid, {:text, json}, :completed),
      else: Socket.send_frame(pid, {:text, json})
  end

  @impl true
  def handle_sent(:completed, state), do: %{state | shutdown_payload: nil}

  def close(pid), do: Socket.retire(pid)

  @impl true
  def handle_frame({kind, data}, state) when kind in [:text, :binary] do
    decoded = LiveInteractions.decode(data)

    payload =
      case decoded do
        {:ok, {:created, _}} -> LiveInteractions.complete()
        {:ok, :attached} -> LiveInteractions.complete()
        {:ok, {:completed, _}} -> nil
        _ -> state.shutdown_payload
      end

    ref = make_ref()
    send(state.owner, {:vxpipe_sts_transport, self(), {:decoded, decoded, ref}})
    {:await, ref, %{state | shutdown_payload: payload}}
  end

  def handle_frame(_, state), do: ended(:invalid_frame, state)

  @impl true
  def handle_peer_close(:normal_or_no_status, state), do: ended(:peer_closed, state)
  def handle_peer_close(_, state), do: ended(:connection_lost, state)

  @impl true
  def handle_disconnect(_, state), do: ended(:connection_lost, state)

  defp ended(reason, state) do
    send(state.owner, {:vxpipe_sts_transport, self(), {:closed, reason}})
    {:ok, state}
  end
end
