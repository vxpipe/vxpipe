defmodule Vxpipe.Console.ModelPricing.Cache do
  @moduledoc """
  One supervised worker and protected read table per pricing source.
  Refresh never waits on the other source or blocks the Flow editor.
  """
  use GenServer

  alias Vxpipe.Console.ModelPricing.Feed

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
      _ -> refresh(state)
    end
  end

  defp remaining(%{checked_at: nil}), do: 0

  defp remaining(state) do
    @lifetime - max(DateTime.diff(state.now.(), state.checked_at, :millisecond), 0)
  end

  defp refresh(state) do
    case fetch(state) do
      {:ok, prices, tag} ->
        :ets.insert(state.table, {:prices, prices})
        schedule(%{state | etag: tag, checked_at: state.now.()}, @lifetime)

      :not_modified when is_binary(state.etag) ->
        schedule(%{state | checked_at: state.now.()}, @lifetime)

      _ ->
        :ets.delete(state.table, :prices)
        schedule(%{state | etag: nil, checked_at: nil}, @retry)
    end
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
