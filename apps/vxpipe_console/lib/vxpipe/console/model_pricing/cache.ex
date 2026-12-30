defmodule Vxpipe.Console.ModelPricing.Cache do
  @moduledoc """
  One supervised worker and protected read table per pricing source.
  Refresh never waits on the other source or blocks the Flow editor.
  """
  use GenServer

  alias Vxpipe.AgentRuntime.ModelCatalog
  alias Vxpipe.Console.ModelPricing.{Feed, Snapshot}

  @lifetime :timer.hours(24)
  @retry :timer.hours(1)

  def child_spec(options) do
    %{id: Keyword.fetch!(options, :name), start: {__MODULE__, :start_link, [options]}}
  end

  def start_link(options) do
    GenServer.start_link(__MODULE__, options, name: Keyword.fetch!(options, :name))
  end

  def cached(name) do
    case :ets.lookup(name, :prices) do
      [{:prices, prices}] -> prices
      [] -> %{}
    end
  rescue
    # The cache can be cold or restarting while a user edits a Flow.
    ArgumentError -> %{}
  end

  @impl true
  def init(options) do
    name = Keyword.fetch!(options, :name)

    state = %{
      table: :ets.new(name, [:named_table, :protected, read_concurrency: true]),
      source: Keyword.fetch!(options, :source),
      fetch: Keyword.get(options, :fetch, &Feed.fetch/2),
      repository: Keyword.get_lazy(options, :repository, &ModelCatalog.repository/0),
      now: Keyword.get(options, :now, &DateTime.utc_now/0),
      checked_at: nil,
      timer: nil,
      etag: nil
    }

    send(self(), :refresh)
    {:ok, state}
  end

  @impl true
  def handle_info(:refresh, state) do
    if state.timer, do: Process.cancel_timer(state.timer)

    case remaining(state) do
      delay when delay > 0 -> schedule(state, delay)
      _ -> restore_or_refresh(state)
    end
  end

  defp remaining(%{checked_at: nil}), do: 0

  defp remaining(state) do
    @lifetime - max(DateTime.diff(state.now.(), state.checked_at, :millisecond), 0)
  end

  defp restore_or_refresh(state) do
    with {:ok, prices, tag, checked_at} <- Snapshot.load(state.repository, state.source),
         delay when delay > 0 <- remaining(%{state | checked_at: checked_at}) do
      :ets.insert(state.table, {:prices, prices})
      schedule(%{state | etag: tag, checked_at: checked_at}, delay)
    else
      _ -> refresh(state)
    end
  end

  defp refresh(state) do
    case fetch(state) do
      {:ok, prices, tag} ->
        :ets.insert(state.table, {:prices, prices})
        accept(state, prices, tag)

      :not_modified when is_binary(state.etag) ->
        accept(state, cached(state.table), state.etag)

      _ ->
        :ets.delete(state.table, :prices)
        schedule(%{state | etag: nil, checked_at: nil}, @retry)
    end
  end

  defp accept(state, prices, tag) do
    now = state.now.()
    _ = Snapshot.save(state.repository, state.source, prices, tag, now)
    schedule(%{state | etag: tag, checked_at: now}, @lifetime)
  end

  defp schedule(state, delay) do
    timer = Process.send_after(self(), :refresh, delay)
    {:noreply, %{state | timer: timer}, :hibernate}
  end

  defp fetch(state) do
    state.fetch.(state.source, state.etag)
  rescue
    _error in [Req.TransportError, Req.HTTPError] -> :unavailable
  end
end
