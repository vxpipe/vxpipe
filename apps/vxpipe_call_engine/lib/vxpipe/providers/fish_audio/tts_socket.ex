defmodule Vxpipe.Providers.FishAudio.TTSSocket do
  @moduledoc "Route one MessagePack synthesis at a time until its successful finish."
  @behaviour Vxpipe.CallEngine.Speech.Socket
  alias Vxpipe.CallEngine.Speech.Socket
  alias Vxpipe.Providers.FishAudio.{Protocol, TTSSession}

  def accepts?(provider), do: provider == TTSSession

  def start_link(options) do
    Socket.start_link(Keyword.put(options, :connect_mode, :deferred), __MODULE__, %{
      owner: Keyword.fetch!(options, :owner),
      context: nil,
      stopped?: false,
      shutdown_payload: {:close, 1000, ""},
      keepalive_interval: 30_000
    })
  end

  def send_control(socket, {:append, context, bytes}),
    do: Socket.send_frame(socket, {:binary, bytes}, {:start, context})

  def send_control(socket, {:finish, context, bytes}),
    do: Socket.send_frame(socket, {:binary, bytes}, {:stop, context})

  def send_control(socket, bytes), do: Socket.send_frame(socket, {:binary, bytes})

  def close(socket, nil), do: Socket.send_frame(socket, {:close, 1000, ""})

  @impl true
  def handle_sent({:start, context}, %{context: nil} = state),
    do: %{state | context: context, stopped?: false}

  def handle_sent({:stop, context}, %{context: context} = state), do: %{state | stopped?: true}

  @impl true
  def handle_frame(frame, %{context: context} = state) when is_binary(context) do
    case Protocol.decode(frame) do
      {:ok, %{"event" => "audio", "audio" => %Msgpax.Bin{data: pcm}}} ->
        case TTSSession.validate_audio(pcm) do
          {:audio, audio} ->
            ref = make_ref()
            send(state.owner, {:vxpipe_tts_transport, self(), {:audio, ref, {context, audio}}})
            {:await, ref, state}

          _ ->
            fail(state)
        end

      {:ok, %{"event" => "finish", "reason" => reason}} ->
        if completed?(state.stopped?, reason == "stop") do
          send(state.owner, {:vxpipe_tts_transport, self(), {:control, {:final, context}}})
          {:ok, %{state | context: nil}}
        else
          fail(state)
        end

      _ ->
        fail(state)
    end
  end

  def handle_frame(_, state), do: fail(state)

  @doc false
  def completed?(stopped?, successful?), do: stopped? and successful?

  @impl true
  def handle_disconnect(_, state), do: fail(state)
  @impl true
  def handle_peer_close(_, state), do: fail(state)

  defp fail(state) do
    send(state.owner, {:vxpipe_tts_transport, self(), {:control, {:error, :provider_failure}}})
    {:ok, state}
  end
end
