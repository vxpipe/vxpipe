defmodule Vxpipe.Console.ReleaseUpdates do
  @moduledoc """
  A single supervised poller owns the cached release for this Console instance.
  Navigation reads the protected table directly, even during a slow refresh.
  """
  use GenServer

  alias Vxpipe.Console.ReleaseVersion

  def start_link(options) do
    name = Keyword.get(options, :name, __MODULE__)
    GenServer.start_link(__MODULE__, {name, options}, name: name)
  end

  def cached(name \\ __MODULE__) do
    case :ets.lookup(name, :release) do
      [{:release, release}] -> release
      [] -> nil
    end
  rescue
    # The optional worker may be starting or restarting.
    ArgumentError -> nil
  end

  @impl true
  def init({name, options}) do
    state = %{
      table: :ets.new(name, [:named_table, :protected, read_concurrency: true]),
      installed:
        Keyword.get(options, :installed, to_string(Application.spec(:vxpipe_console, :vsn))),
      interval: Keyword.get(options, :interval, :timer.hours(6)),
      fetch: Keyword.get(options, :fetch, &ReleaseVersion.fetch/1),
      etag: nil
    }

    send(self(), :refresh)
    {:ok, state}
  end

  @impl true
  def handle_info(:refresh, state) do
    etag =
      case fetch(state) do
        {:ok, latest, etag} ->
          release = %{
            latest_version: latest,
            update_available: Version.compare(latest, state.installed) == :gt
          }

          :ets.insert(state.table, {:release, release})
          etag

        :not_modified when not is_nil(state.etag) ->
          state.etag

        _ ->
          :ets.delete(state.table, :release)
          nil
      end

    Process.send_after(self(), :refresh, state.interval)
    {:noreply, %{state | etag: etag}}
  end

  defp fetch(state) do
    state.fetch.(state.etag)
  rescue
    _error in [Req.TransportError, Req.HTTPError] -> :unavailable
  end
end
