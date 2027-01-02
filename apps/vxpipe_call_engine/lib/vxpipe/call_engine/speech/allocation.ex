defmodule Vxpipe.CallEngine.Speech.Allocation do
  @moduledoc "An exact speech allocation generation, including cancellation before provider creation."
  @enforce_keys [:scope, :generation, :owner, :consumer, :lease, :deadline, :token, :call_timeout]
  @derive {Inspect, only: [:generation, :owner, :deadline]}
  defstruct @enforce_keys ++ [finite_input_deadline: nil]
  @type t :: %__MODULE__{}

  @doc false
  def pending?(allocation), do: :atomics.get(allocation.token, 1) == 0

  @doc false
  def valid?(allocation), do: status(allocation) == :live

  @doc false
  def status(allocation) do
    case :atomics.get(allocation.token, 1) do
      0 ->
        if System.monotonic_time(:millisecond) < allocation.deadline, do: :live, else: :cancelled

      1 ->
        :live

      2 ->
        :cancelled

      3 ->
        :closed
    end
  end

  # Preserve the first retirement reason. Scope shutdown can kill a provider
  # before Channel sees :retire, and later cleanup must not overwrite close.
  @doc false
  def cancel(allocation, reason \\ :session_failed) do
    terminal = if reason == :closed, do: 3, else: 2

    case :atomics.compare_exchange(allocation.token, 1, 0, terminal) do
      1 -> :atomics.compare_exchange(allocation.token, 1, 1, terminal)
      _ -> :ok
    end

    :ok
  end

  @doc false
  def activate(allocation) do
    if valid?(allocation),
      do: :atomics.compare_exchange(allocation.token, 1, 0, 1) in [:ok, 1],
      else: false
  end
end
