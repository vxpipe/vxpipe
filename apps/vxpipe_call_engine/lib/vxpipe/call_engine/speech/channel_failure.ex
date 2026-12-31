defmodule Vxpipe.CallEngine.Speech.ChannelFailure do
  @moduledoc false

  alias Vxpipe.CallEngine.Speech.{
    Allocation,
    EventQueue,
    FiniteInput,
    ProviderName,
    ScopeControl,
    STSControl
  }

  def input_failed(state) do
    state = STSControl.failed(state)
    retire(state.allocation)
    reply_input(state.input, {:error, :session_failed})
    reply_pending_cancel(state.cancellation, {:error, :session_failed})
    ScopeControl.failed(state.allocation, :session_failed)
    {:stop, :normal, state}
  end

  def reply_pending_cancel(%{pending: pending}, reply) when not is_nil(pending),
    do: reply_input(pending, reply)

  def reply_pending_cancel(_cancellation, _reply), do: :ok

  def reply_input(nil, _reply), do: :ok
  def reply_input(%{from: nil}, _reply), do: :ok
  def reply_input(%{from: from}, reply), do: GenServer.reply(from, reply)

  def reply_after_ack(%{producer_down?: true, events: events} = state) do
    if EventQueue.idle?(events) do
      finish_producer_failure_drain(state)
      {:stop, :normal, :ok, state}
    else
      {:reply, :ok, state}
    end
  end

  def reply_after_ack(state), do: {:reply, :ok, state}

  def begin_producer_failure_drain(state, reason \\ :session_failed) do
    if state.producer_monitor, do: Process.demonitor(state.producer_monitor, [:flush])
    if state.producer, do: Process.exit(state.producer, :kill)

    state = state |> STSControl.failed() |> settle_draining_input()

    timer =
      state.producer_drain_timer ||
        Process.send_after(
          self(),
          {:producer_drain_expired, state.allocation.generation},
          state.call_timeout
        )

    %{
      state
      | producer: nil,
        producer_monitor: nil,
        producer_down?: true,
        producer_drain_timer: timer,
        producer_down_reason: reason
    }
  end

  def finish_producer_failure_drain(state) do
    if state.producer_drain_timer, do: Process.cancel_timer(state.producer_drain_timer)
    retire(state.allocation)
    ScopeControl.failed(state.allocation, state.producer_down_reason)
    :ok
  end

  def drainable_stt_failure?(state) do
    state.descriptor.kind == :stt and FiniteInput.drainable?(state.finish) and
      (EventQueue.pending_kind?(state.events, :turn_ended) or
         EventQueue.pending_kind?(state.events, :recognition_window) or
         (state.active? and EventQueue.pending_kind?(state.events, :recognition_acknowledged)))
  end

  def drainable_sts_usage?(state) do
    state.descriptor.kind == :sts and EventQueue.pending_kind?(state.events, :provider_usage)
  end

  defguard is_sts_shutdown(reason)
           when reason in [:reseed_failed, :moderation, :model_mismatch, :model_unavailable]

  def producer_down(
        %{descriptor: %{kind: :sts, continuity: :history_reseed}} = state,
        {:shutdown, reason}
      )
      when is_sts_shutdown(reason), do: provider_shutdown(state, reason)

  def producer_down(state, reason) do
    state = %{state | producer: nil, producer_monitor: nil, producer_down?: true}

    drain? =
      awaiting_stt_ack?(state) or drainable_stt_failure?(state) or drainable_sts_usage?(state)

    case producer_exit(state.started?, reason, drain?) do
      {:report, failure} ->
        stop_with_reason(state, failure)

      :drain ->
        {:noreply, begin_producer_failure_drain(state)}

      :retire ->
        retire(state.allocation)
        {:stop, :normal, state}
    end
  end

  # Before Channel.started/2, queued events cannot reach the consumer. Stopping
  # the channel also stops the initializer, so report its rejection here first.
  def producer_exit(false, :initialization_failed, _drain?), do: {:report, :initialization_failed}
  def producer_exit(_started?, _reason, true), do: :drain
  def producer_exit(_started?, _reason, false), do: :retire

  # A provider may close before the consumer acknowledges its delivered ready event.
  # Only drain evidence already dispatched, never activate a prepared allocation.
  defp awaiting_stt_ack?(%{
         descriptor: %{kind: :stt},
         events: %{awaiting: %{kind: :ready, readiness: :provider_acknowledged}}
       }),
       do: true

  defp awaiting_stt_ack?(_state), do: false

  def retire(allocation) do
    Allocation.cancel(allocation)

    case ProviderName.whereis_name(allocation) do
      :undefined -> :ok
      pid -> Process.exit(pid, :kill)
    end
  end

  def fail(state, reason) do
    state = STSControl.failed(state)
    retire(state.allocation)
    ScopeControl.failed(state.allocation, reason)
    {:stop, :normal, {:error, reason}, state}
  end

  defp provider_shutdown(state, reason) do
    if drainable_sts_usage?(state) do
      {:noreply, begin_producer_failure_drain(state, reason)}
    else
      stop_with_reason(state, reason)
    end
  end

  defp stop_with_reason(state, reason) do
    retire(state.allocation)
    ScopeControl.failed(state.allocation, reason)
    {:stop, :normal, state}
  end

  defp settle_draining_input(%{input: nil} = state), do: state

  defp settle_draining_input(%{input: input} = state) do
    Process.cancel_timer(input.timer)
    reply_input(input, {:error, :closed})
    %{state | input: nil}
  end
end
