defmodule Vxpipe.Gateway.Dialer.MediaCleanup do
  @moduledoc """
  Retire private media even after the dialer owner has died.

  Both processes register before admitting media. Recovery stops the session
  first since only that session can admit the transport. If either shutdown
  is still pending, a later sweep retries the same incarnation.
  """
  alias Vxpipe.Gateway.Dialer

  @timeout 1_500

  def register(kind, snapshot) when kind in [:session, :transport] do
    case Registry.register(Dialer.Registry, key(kind, snapshot), nil) do
      {:ok, _} -> :ok
      {:error, _} -> {:error, :cleanup_unavailable}
    end
  end

  def confirm(run, room_status) do
    room = %{
      tenant_id: run.draft.tenant_key,
      room_id: run.room_id,
      incarnation_id: run.incarnation_id
    }

    session = stop_session(room)
    transport = stop_transport(room)
    outcome(room_status, session, transport)
  end

  @doc false
  def outcome(room, session, transport) do
    if room == :retired and session and transport, do: :retired, else: :pending
  end

  defp key(kind, room), do: {kind, room.tenant_id, room.room_id, room.incarnation_id}

  defp find(kind, room),
    do: GenServer.whereis({:via, Registry, {Dialer.Registry, key(kind, room)}})

  # A stalled session cannot handle its owner's DOWN. Terminating this
  # temporary worker also triggers supervised shutdown of the WebRTC tree.
  defp stop_session(room) do
    case find(:session, room) do
      nil -> true
      pid -> shutdown_session(pid)
    end
  end

  defp shutdown_session(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :shutdown)

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> true
    after
      @timeout ->
        Process.demonitor(ref, [:flush])
        false
    end
  end

  # Request an orderly OTP shutdown even if the supervisor hasn't processed
  # its session watcher's exit. A timeout alone cannot release the slot.
  def stop_transport(room) do
    case find(:transport, room) do
      nil -> true
      pid -> Supervisor.stop(pid, :shutdown, @timeout) == :ok
    end
  catch
    :exit, _ -> is_nil(find(:transport, room))
  end
end
