defmodule Vxpipe.Calls.Dialer.Sweeper do
  @moduledoc """
  Schedules the closest private deadline, with a bounded catch-up scan on startup
  and a periodic fallback for missed signals and owner loss.
  """
  use GenServer
  require Logger
  alias Vxpipe.Calls.Repositories

  @interval 5_000
  def start_link(options),
    do: GenServer.start_link(__MODULE__, options, name: Keyword.get(options, :name, __MODULE__))

  def schedule(server \\ __MODULE__, deadline), do: GenServer.cast(server, {:schedule, deadline})
  def sweep(server), do: GenServer.call(server, :sweep)

  @impl true
  def init(options) do
    state = %{
      repository: Keyword.fetch!(options, :repository),
      recover: Keyword.get(options, :recover, fn _run -> :ok end),
      now: Keyword.get(options, :now, &DateTime.utc_now/0),
      batch_size: Keyword.get(options, :batch_size, 64),
      failures: 0,
      overdue: false,
      timer: nil
    }

    {:ok, state, {:continue, :sweep}}
  end

  @impl true
  def handle_continue(:sweep, state), do: {:noreply, perform(state)}

  @impl true
  def handle_call(:sweep, _, state), do: {:reply, :ok, perform(state)}

  @impl true
  def handle_cast({:schedule, deadline}, state) do
    delay = until(deadline, state.now.())
    left = Process.read_timer(state.timer) || 0

    if delay < left and state.failures == 0,
      do: {:noreply, arm(state, delay)},
      else: {:noreply, state}
  end

  @impl true
  def handle_info({:timeout, timer, :sweep}, %{timer: timer} = state),
    do: {:noreply, perform(state)}

  def handle_info({:timeout, _, :sweep}, state), do: {:noreply, state}

  defp perform(state) do
    now = state.now.()

    with {:ok, count} <- Repositories.call(state.repository, :purge, [now, state.batch_size]),
         {:ok, next} <- Repositories.call(state.repository, :next_expiration, []),
         {:ok, abandoned} <-
           Repositories.call(state.repository, :abandoned, [now, state.batch_size]) do
      Enum.each(abandoned, &recover(&1, state.recover))
      current = state.now.()
      overdue = next != nil and DateTime.diff(current, next, :second) >= 1
      if alert?(overdue, state.overdue), do: Logger.warning("Flow dialer deletion is overdue")
      delay = next_delay(next, current, count == state.batch_size)
      arm(%{state | failures: 0, overdue: overdue}, delay)
    else
      _ -> retry(state)
    end
  catch
    _, _ -> retry(state)
  end

  # The adapter only schedules asynchronous owner work. A lost node must
  # neither interrupt the batch nor keep the deadline sweep waiting for media.
  defp recover(run, enqueue) do
    enqueue.(run)
  catch
    _, _ -> Logger.warning("Flow dialer owner recovery could not be scheduled")
  end

  @doc false
  def alert?(overdue, warned), do: overdue and not warned

  defp next_delay(_, _, true), do: 0
  defp next_delay(nil, _, _), do: @interval

  defp next_delay(deadline, now, _) do
    # Another worker may have a due row locked.
    until(deadline, now) |> max(25) |> min(@interval)
  end

  defp retry(state) do
    Logger.warning("Flow dialer cleanup unavailable, retrying")
    failures = state.failures + 1
    arm(%{state | failures: failures}, backoff(failures))
  end

  @doc false
  def backoff(failures), do: min(@interval, 100 * Integer.pow(2, min(failures, 6)))
  defp until(deadline, now), do: max(0, DateTime.diff(deadline, now, :millisecond))

  defp arm(state, delay) do
    if state.timer, do: Process.cancel_timer(state.timer)
    %{state | timer: :erlang.start_timer(delay, self(), :sweep)}
  end
end
