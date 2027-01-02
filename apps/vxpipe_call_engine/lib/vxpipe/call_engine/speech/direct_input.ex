defmodule Vxpipe.CallEngine.Speech.DirectInput do
  @moduledoc false

  alias Vxpipe.CallEngine.Speech.{Allocation, Input}

  # Called only after the channel has verified the binding producer. Keep
  # this sequence independent of the worker's permits for other commands.
  def bind(:bind, state), do: {:reply, :ok, state}

  def bind(:bind_direct_stt, state) do
    if Input.streaming_stt?(
         state.descriptor.kind,
         state.allocation.finite_input_deadline,
         state.clip?
       ) do
      permit = make_ref()
      {:reply, {:ok, {self(), permit}}, %{state | direct_permit: permit}}
    else
      {:reply, {:ok, nil}, state}
    end
  end

  def submit(state, input, operation) do
    next = make_ref()
    target = {state.producer, next}

    GenServer.cast(
      state.producer,
      {:stt_input, state.direct_permit, next, input.command.deadline, operation}
    )

    input = Map.put(input, :stream, target)
    %{state | input: input, direct_permit: next}
  end

  # Advance before acceptance so a busy response also consumes the permit.
  # The channel holds its single slot until the inner provider has answered.
  def receive_input(
        {:stt_input, permit, next, deadline, operation},
        %{direct_input: {channel, current}} = state,
        accept
      )
      when is_reference(next) do
    case advance(current, permit, next) do
      {:ok, delivery} ->
        state = %{state | direct_input: {channel, delivery}}
        deliver(state, deadline, operation, accept)

      :stale ->
        {:noreply, state}
    end
  end

  def receive_input(_stale, state, _accept), do: {:noreply, state}

  @doc false
  def advance(current, current, next) when next != current, do: {:ok, next}
  def advance(_current, _permit, _next), do: :stale

  defp deliver(%{direct_input: {channel, next}} = state, deadline, operation, accept) do
    if Input.deliverable?(
         Allocation.valid?(state.allocation),
         deadline,
         System.monotonic_time(:millisecond)
       ) do
      complete(accept.(operation, state), channel, next)
    else
      complete({:stop, :normal, {:error, :session_failed}, state}, channel, next)
    end
  end

  defp complete({:reply, result, state}, channel, next) when result in [:ok, {:error, :busy}] do
    GenServer.cast(channel, {:input_result, next, self(), result})
    {:noreply, state}
  end

  defp complete({:stop, reason, _error, state}, channel, next) do
    GenServer.cast(channel, {:input_result, next, self(), {:error, :session_failed}})
    {:stop, reason, state}
  end
end
