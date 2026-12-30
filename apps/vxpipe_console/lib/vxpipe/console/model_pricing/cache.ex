defmodule Vxpipe.Console.ModelPricing.Cache do
  @moduledoc """
  One supervised worker and protected read table per pricing source.
  Refresh never waits on the other source or blocks the Flow editor.
  """
  use GenServer

  alias Vxpipe.Console.ModelPricing.Feed

  @interval :timer.hours(1)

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
      etag: nil
    }

    send(self(), :refresh)
    {:ok, state}
  end

  @impl true
  def handle_info(:refresh, state) do
    etag =
      case fetch(state) do
        {:ok, prices, tag} ->
          :ets.insert(state.table, {:prices, prices})
          tag

        :not_modified when is_binary(state.etag) ->
          state.etag

        _ ->
          :ets.delete(state.table, :prices)
          nil
      end

    Process.send_after(self(), :refresh, @interval)
    {:noreply, %{state | etag: etag}, :hibernate}
  end

  defp fetch(state) do
    state.fetch.(state.source, state.etag)
  rescue
    _error in [Req.TransportError, Req.HTTPError] -> :unavailable
  end
end
