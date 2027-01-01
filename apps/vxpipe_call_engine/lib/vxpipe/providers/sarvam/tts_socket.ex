defmodule Vxpipe.Providers.Sarvam.TTSSocket do
  @moduledoc "Associates untagged Bulbul audio with one flushed utterance at a time."
  @behaviour Vxpipe.CallEngine.Speech.Socket
  alias Vxpipe.CallEngine.Speech.Socket
  alias Vxpipe.Providers.Sarvam.TTSSession

  def accepts?(provider), do: provider == TTSSession

  def start_link(options) do
    Socket.start_link(Keyword.put(options, :connect_mode, :deferred), __MODULE__, %{
      owner: Keyword.fetch!(options, :owner),
      context: nil
    })
  end

  def send_control(socket, {:append, context, payload}),
    do: Socket.send_frame(socket, {:text, payload}, context)

  def send_control(socket, payload), do: Socket.send_frame(socket, {:text, payload})
  def close(socket, nil), do: GenServer.stop(socket, :normal, 5_000)

  @impl true
  def handle_sent(context, %{context: nil} = state), do: %{state | context: context}

  @impl true
  def handle_frame({:text, payload}, %{context: id} = state)
      when is_binary(id) and byte_size(payload) <= 1_500_000 do
    case JSON.decode(payload) do
      {:ok, %{"type" => "audio", "data" => %{"audio" => encoded, "content_type" => "audio/pcm"}}}
      when is_binary(encoded) ->
        with {:ok, pcm} <- Base.decode64(encoded),
             {:audio, audio} <- TTSSession.validate_audio(pcm) do
          ref = make_ref()
          send(state.owner, {:vxpipe_tts_transport, self(), {:audio, ref, {id, audio}}})
          {:await, ref, state}
        else
          _ -> fail(state)
        end

      {:ok, %{"type" => "event", "data" => %{"event_type" => "final"}}} ->
        send(state.owner, {:vxpipe_tts_transport, self(), {:control, {:final, id}}})
        {:ok, %{state | context: nil}}

      _ ->
        fail(state)
    end
  end

  def handle_frame(_, state), do: fail(state)

  @impl true
  def handle_disconnect(_, state), do: fail(state)
  @impl true
  def handle_peer_close(_, state), do: fail(state)

  defp fail(state) do
    send(state.owner, {:vxpipe_tts_transport, self(), {:control, {:error, :provider_failure}}})
    {:ok, state}
  end
end
