defmodule Vxpipe.Providers.FishAudio.LiveSocket do
  @moduledoc false
  @behaviour Vxpipe.CallEngine.Speech.Socket
  alias Vxpipe.CallEngine.Speech.Socket

  def start_link(options) do
    Socket.start_link(Keyword.put(options, :connect_mode, :deferred), __MODULE__, %{
      owner: Keyword.fetch!(options, :owner)
    })
  end

  def write(socket, frame), do: Socket.send_frame(socket, frame)
  def close(socket), do: GenServer.stop(socket, :normal, 1_000)

  @impl true
  def handle_frame(frame, state) do
    ref = make_ref()
    send(state.owner, {:vxpipe_fish_live, self(), ref, frame})
    {:await, ref, state}
  end

  @impl true
  def handle_disconnect(_reason, state) do
    send(state.owner, {:vxpipe_fish_closed, self()})
    {:ok, state}
  end
end
