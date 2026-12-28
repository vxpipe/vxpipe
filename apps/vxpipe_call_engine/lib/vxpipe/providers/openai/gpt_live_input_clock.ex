defmodule Vxpipe.Providers.OpenAI.GPTLiveInputClock do
  @moduledoc "Advance GPT Live input and inferred caller turns during bounded microphone gaps."
  alias Vxpipe.CallEngine.Speech.Duplex.{BurstResponses, TurnInference}
  alias Vxpipe.CallEngine.Speech.Event
  alias Vxpipe.Providers.OpenAI.{GPTLive, GPTLivePlatform}

  @gap_frame :binary.copy(<<0, 0>>, 480)
  @gap_limit_ms 15_000

  @doc false
  def fill_gap?(ready, muted, closing, remaining),
    do: ready and not muted and not closing and remaining >= 20

  def submit(state, context, pcm) do
    with {:ok, command} <- GPTLive.audio_append(pcm),
         :ok <- state.wire_module.send_control(state.wire, JSON.encode!(command)) do
      {bursts, []} = BurstResponses.input_accepted(state.bursts, context)
      duration = div(byte_size(pcm) * 1_000, 48_000)
      state = %{state | latest_context: context, bursts: bursts}

      case advance_input(state, duration) do
        {:ok, next} -> {:reply, :ok, schedule_gap(next, duration + 80, @gap_limit_ms)}
        _failure -> {:stop, {:shutdown, :session_failed}, {:error, :session_failed}, state}
      end
    else
      _failure -> {:reply, {:error, :session_failed}, state}
    end
  end

  def tick(state, remaining) do
    muted = state.held? or not is_nil(state.pending_hold)
    state = %{state | gap_timer: nil}

    if fill_gap?(state.ready?, muted, not is_nil(state.close_timer), remaining) do
      with {:ok, command} <- GPTLive.audio_append(@gap_frame),
           :ok <- state.wire_module.send_control(state.wire, JSON.encode!(command)),
           {:ok, next} <- advance_input(state, 20) do
        {:noreply, schedule_gap(next, 20, remaining - 20)}
      else
        {:error, :connection_lost} ->
          # A timed out write can precede the transport notice. Preserve any
          # already queued terminal reason and let the wire identity fence duplicates.
          send(self(), {:vxpipe_sts_transport, state.wire, {:closed, :connection_lost}})
          {:noreply, state}

        _ ->
          {:stop, {:shutdown, :session_failed}, state}
      end
    else
      {:noreply, state}
    end
  end

  def emit_events(state, events) do
    Enum.reduce_while(events, :ok, fn {kind, fields}, :ok ->
      case Event.emit(state.channel, kind, fields) do
        :ok -> {:cont, :ok}
        _failure -> {:halt, {:error, :session_failed}}
      end
    end)
  end

  # A muted or discontinuous microphone can stop sending packets while GPT Live
  # needs the input timeline for a reply. Silence never admits a new caller.
  defp schedule_gap(state, delay, remaining) do
    if state.gap_timer, do: Process.cancel_timer(state.gap_timer)
    timer = :erlang.start_timer(delay, self(), {:input_gap, remaining})
    %{state | gap_timer: timer}
  end

  defp advance_input(state, duration) do
    {inference, events} = TurnInference.audio_pushed(state.inference, duration)
    state = %{state | inference: inference, input_ms: state.input_ms + duration}
    next = GPTLivePlatform.caller(state, events)
    with :ok <- emit_events(next, events), do: {:ok, next}
  end
end
