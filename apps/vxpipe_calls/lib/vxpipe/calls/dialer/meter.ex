defmodule Vxpipe.Calls.Dialer.Meter do
  @moduledoc """
  Accepts authorized, typed observations independently of room and editor processes.
  Writes can outlive a disconnected browser, within the original private lifetime.
  """
  use GenServer
  require Logger

  alias Vxpipe.CallEngine.Usage.Observation
  alias Vxpipe.Calls.Dialer.Usage

  def start_link(options),
    do: GenServer.start_link(__MODULE__, options, name: Keyword.get(options, :name, __MODULE__))

  @impl true
  def init(options), do: {:ok, options}

  @impl true
  def handle_info({:dialer_usage, expires, observations}, options) do
    Enum.each(observations, &persist(&1, expires, 0, options))
    {:noreply, options}
  end

  def handle_info({:retry, observation, expires, attempts}, options) do
    persist(observation, expires, attempts, options)
    {:noreply, options}
  end

  defp persist(%Observation{} = observation, expires, attempts, options) do
    left = DateTime.diff(expires, DateTime.utc_now(), :millisecond)

    if left > 0 do
      case store(observation, options) do
        {:ok, _} ->
          :ok

        {:error, :not_found} ->
          :ok

        {:error, :usage_observation_conflict} ->
          Logger.warning("Conflicting private usage observation")

        _ ->
          if attempts == 0, do: Logger.warning("Private usage write unavailable, retrying")
          delay = min(5_000, 100 * Integer.pow(2, min(attempts, 6)))

          if delay < left,
            do: Process.send_after(self(), {:retry, observation, expires, attempts + 1}, delay)
      end
    end
  end

  defp store(observation, options) do
    Usage.record(observation, options)
  catch
    _, _ -> {:error, :unavailable}
  end
end
