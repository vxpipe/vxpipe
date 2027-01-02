defmodule Vxpipe.CallEngine.AudioQuality.Live do
  @moduledoc """
  Discover quality observers on connected nodes. Observers own their counters.
  Inspection has one time budget across all legs and never waits on the media owner.
  """

  @timeout_ms 100
  @join_timeout_ms 50

  def child_spec(_options) do
    %{id: __MODULE__, start: {:pg, :start_link, [__MODULE__]}}
  end

  # Joining :pg can wait indefinitely. Discovery must never prevent an
  # observer from draining a final sample to its independent archive queue.
  def watch(%{identity: identity}) do
    scope = {identity.tenant_id, identity.call_id, identity.room_id, identity.incarnation_id}
    owner = self()

    with pid when is_pid(pid) <- Process.whereis(__MODULE__),
         :ok <- join(scope, owner) do
      Process.monitor(pid)
    else
      _ -> :retry
    end
  catch
    :exit, _ -> :retry
  end

  def watch(_port), do: nil

  defp join(scope, owner) do
    if owner in :pg.get_local_members(__MODULE__, scope) do
      :ok
    else
      task =
        Task.Supervisor.async_nolink(Vxpipe.CallEngine.AudioQuality.DiscoveryTasks, fn ->
          :pg.join(__MODULE__, scope, owner)
        end)

      case Task.yield(task, @join_timeout_ms) || Task.shutdown(task, :brutal_kill) do
        {:ok, :ok} -> :ok
        _ -> :retry
      end
    end
  end

  def snapshots(scope, limit) do
    deadline = {:abs, System.monotonic_time(:millisecond) + @timeout_ms}

    :pg.get_members(__MODULE__, scope)
    |> Enum.uniq()
    |> Enum.take(limit)
    |> Enum.sort()
    |> Enum.map(&:gen_server.send_request(&1, :audio_quality_snapshot))
    |> Enum.flat_map(fn request ->
      case :gen_server.receive_response(request, deadline) do
        {:reply, samples} when is_list(samples) -> samples
        _unavailable -> []
      end
    end)
  end
end
