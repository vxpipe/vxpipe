defmodule Vxpipe.Gateway.Dialer.Observer do
  @moduledoc """
  One editor watches a monotonically increasing change cursor. Only opaque
  wakeups cross this subscription. Each read checks access again and has
  its own revision so a delayed response cannot replace a newer snapshot.
  """
  alias Vxpipe.CallEngine.LiveInspection.Buffer
  alias Vxpipe.Calls.Dialer.Inspection

  @derive {Inspect, only: [:cursor, :revision]}
  defstruct [:metadata, :listener, :last, cursor: 0, revision: 0, discarded: false]

  def new(plan) do
    {:ok, metadata} = Inspection.capture(plan)
    %__MODULE__{metadata: metadata}
  end

  def listen(observer, cursor, subscriber) do
    case subscription(observer.discarded, observer.cursor, cursor) do
      :closed ->
        {{:error, :not_found}, observer}

      :current ->
        {:current, observer}

      :wait ->
        observer = notify(observer)
        ref = Process.monitor(subscriber)
        {{:wait, self(), ref}, %{observer | listener: {subscriber, ref}}}
    end
  end

  @doc false
  def subscription(true, _, _), do: :closed
  def subscription(false, cursor, cursor), do: :wait
  def subscription(false, _, _), do: :current

  def current?({revision, phase}, expected, current),
    do: revision == expected and phase == current

  def changed(observer) do
    %{notify(observer) | cursor: observer.cursor + 1}
  end

  defp notify(%{listener: {pid, ref}} = observer) do
    send(pid, {:dialer_update, ref})
    release(observer, ref)
  end

  defp notify(observer), do: observer

  def release(%{listener: {_, ref}} = observer, ref) do
    Process.demonitor(ref, [:flush])
    %{observer | listener: nil}
  end

  def release(observer, _), do: observer

  def wait(:current, _), do: :ok

  def wait({:wait, owner, ref}, timeout) do
    monitor = Process.monitor(owner)

    try do
      receive do
        {:dialer_update, ^ref} -> :ok
        {:DOWN, ^monitor, :process, _, _} -> {:error, :not_found}
      after
        timeout ->
          GenServer.cast(owner, {:release, ref})
          :ok
      end
    after
      Process.demonitor(monitor, [:flush])
    end
  end

  def wait(error, _), do: error

  def discard(observer), do: %{notify(observer) | discarded: true, last: nil, metadata: nil}

  def read(%{discarded: true} = observer, _, _, _), do: {{:error, :not_found}, observer}
  def read(%{metadata: nil} = observer, _, _, _), do: {{:error, :not_connected}, observer}

  def read(observer, run, buffer, usage) do
    snapshot =
      case Buffer.private_snapshot(buffer) do
        {:ok, source} -> source
        _ -> nil
      end

    revision = observer.revision + 1

    case Inspection.project(run, observer.metadata, snapshot, revision, usage) do
      {:ok, view} ->
        view = preserve_last(view, observer.last, snapshot)
        result = %{cursor: observer.cursor, inspection: view, expires_at: run.expires_at}
        {{:ok, result}, %{observer | last: view, revision: revision}}

      error ->
        {error, observer}
    end
  end

  # Preserve only previously filtered evidence if the buffer failed.
  @doc false
  def preserve_last(view, last, nil) when not is_nil(last) do
    %{
      view
      | history: last.history,
        updates: last.updates,
        dropped: last.dropped,
        rejected: last.rejected,
        latest_fact_sequence: last.latest_fact_sequence,
        call: %{view.call | latest_variable_revision: last.call.latest_variable_revision}
    }
  end

  def preserve_last(view, _, _), do: view
end
