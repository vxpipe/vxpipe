defmodule Vxpipe.Providers.MiniMax.TTSSocket do
  @moduledoc "One MiniMax task per participant. Only flush and cancellation end an utterance."
  @behaviour Vxpipe.CallEngine.Speech.Socket
  alias Vxpipe.CallEngine.Speech.Socket
  alias Vxpipe.Providers.MiniMax.{TTSRequest, TTSSession}

  def accepts?(provider), do: provider == TTSSession

  def start_link(options) do
    connection = Keyword.fetch!(options, :connection)

    Socket.start_link(Keyword.put(options, :connect_mode, :deferred), __MODULE__, %{
      owner: Keyword.fetch!(options, :owner),
      sample_rate: connection.sample_rate,
      start_message: connection.start_message,
      keepalive_interval: 30_000,
      phase: :connecting,
      flushed?: false,
      cancelled?: false,
      shutdown_payload: nil,
      context: nil
    })
  end

  def send_control(socket, {op, context, payload}) when op in [:append, :cancel],
    do: Socket.send_frame(socket, {:text, payload}, {op, context})

  def send_control(socket, payload), do: Socket.send_frame(socket, {:text, payload})
  def close(socket, payload), do: Socket.close(socket, payload)

  @impl true
  def handle_sent({:append, context}, %{phase: :ready} = state),
    do: %{state | context: context, phase: :speaking, flushed?: false, cancelled?: false}

  # The flush may have reached the wire while its terminal is still queued
  # in the provider. In either order wait for the explicit cancel receipt.
  def handle_sent({:cancel, context}, state), do: %{state | context: context, phase: :cancelling}

  @impl true
  def handle_frame({:text, payload}, state) do
    case TTSRequest.decode(payload, state.sample_rate) do
      {:ok, event} -> receive_event(event, state)
      _ -> fail(state)
    end
  end

  def handle_frame(_, state), do: fail(state)

  defp receive_event("connected_success", %{phase: :connecting} = state),
    do: notify(%{state | phase: :starting}, {:configure, JSON.encode!(state.start_message)})

  defp receive_event("task_started", %{phase: :starting} = state),
    do:
      notify(
        %{state | phase: :ready, shutdown_payload: TTSSession.close_socket(nil)},
        {:control, :ready}
      )

  defp receive_event("task_flushed", %{phase: :speaking} = state),
    do: finish(%{state | flushed?: true}, :final)

  # A flush is outstanding for every continue. Its receipt can arrive on
  # either side of task_canceled. Both must belong to this same utterance.
  defp receive_event("task_flushed", %{phase: :cancelling} = state),
    do: maybe_cancelled(%{state | flushed?: true})

  defp receive_event("task_canceled", %{phase: :cancelling} = state),
    do: maybe_cancelled(%{state | cancelled?: true})

  defp receive_event(event, %{phase: phase} = state)
       when phase in [:ready, :speaking, :cancelling] and
              event in ["sentence_start", "sentence_end"],
       do: {:ok, state}

  defp receive_event({:chunk, _, _, _}, %{phase: :cancelling} = state), do: {:ok, state}
  defp receive_event({:chunk, _, _}, %{phase: :cancelling} = state), do: {:ok, state}

  defp receive_event({:chunk, pcm, final, timing}, %{phase: :speaking} = state) do
    notify(state, {:control, {:timing, state.context, timing}})
    receive_event({:chunk, pcm, final}, state)
  end

  defp receive_event({:chunk, "", true}, %{phase: :speaking} = state), do: {:ok, state}

  defp receive_event({:chunk, pcm, _final}, %{phase: :speaking} = state) do
    ref = make_ref()
    notify(state, {:audio, ref, {state.context, pcm}})
    {:await, ref, state}
  end

  defp receive_event(_, state), do: fail(state)

  @doc false
  def settled?(flushed?, cancelled?), do: flushed? and cancelled?

  defp maybe_cancelled(state) do
    if settled?(state.flushed?, state.cancelled?),
      do: finish(state, :cancelled),
      else: {:ok, state}
  end

  defp finish(state, terminal) do
    notify(%{state | context: nil, phase: :ready}, {:control, {terminal, state.context}})
  end

  @impl true
  def handle_disconnect(_, state), do: fail(state)
  @impl true
  def handle_peer_close(_, state), do: fail(state)
  defp fail(state), do: notify(state, {:control, {:error, :provider_failure}})

  defp notify(state, message) do
    send(state.owner, {:vxpipe_tts_transport, self(), message})
    {:ok, state}
  end
end
