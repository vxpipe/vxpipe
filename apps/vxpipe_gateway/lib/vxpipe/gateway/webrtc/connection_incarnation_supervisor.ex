defmodule Vxpipe.Gateway.WebRTC.ConnectionIncarnationSupervisor do
  @moduledoc false

  use Supervisor

  alias Vxpipe.Gateway.{CallCleanup, CallCleanupSupervisor, Session}
  alias Vxpipe.Gateway.Dialer.MediaCleanup
  alias Vxpipe.Gateway.Session.Snapshot
  alias Vxpipe.Gateway.WebRTC.{Connection, ConnectionPeerSupervisor}

  def start_link(options), do: Supervisor.start_link(__MODULE__, options)

  def child_spec(options) do
    %{
      id: {__MODULE__, Keyword.fetch!(options, :connection_id)},
      start: {__MODULE__, :start_link, [options]},
      restart: :temporary,
      shutdown: :infinity,
      type: :supervisor
    }
  end

  @impl true
  def init(options) do
    session = Keyword.fetch!(options, :session)

    case register_cleanup(session) do
      :ok ->
        connection = options |> Connection.child_spec() |> Map.put(:significant, true)

        connection =
          if session.dialer, do: Map.put(connection, :shutdown, 1_000), else: connection

        lifetime = if session.dialer, do: session.admission_owner, else: options[:probe_owner]

        children =
          owner_watch(lifetime) ++ [{ConnectionPeerSupervisor, options}, connection]

        Supervisor.init(children,
          strategy: :one_for_one,
          auto_shutdown: :any_significant
        )

      {:error, _reason} ->
        :ignore
    end
  end

  # A private transport must retire with its session, even during ICE
  # gathering or if the connection itself has stopped handling messages.
  # Diagnostic peers retain their separate lifetime binding.
  defp owner_watch(nil), do: []

  defp owner_watch(owner) when is_pid(owner) do
    watch = fn ->
      ref = Process.monitor(owner)

      receive do
        {:DOWN, ^ref, :process, ^owner, _} -> :ok
      end
    end

    [Supervisor.child_spec({Task, watch}, restart: :temporary, significant: true)]
  end

  defp register_cleanup(%Snapshot{dialer: {_, proof}, admission_owner: session} = snapshot) do
    with :ok <- MediaCleanup.register(:transport, snapshot),
         do: Session.track_transport(session, proof)
  end

  defp register_cleanup(session) do
    case Snapshot.cleanup_binding(session) do
      {:ok, nil} ->
        :ok

      {:ok, binding} ->
        with {:ok, tracker} <- CallCleanupSupervisor.lookup(binding),
             :ok <- CallCleanup.register(tracker, :web_rtc, self()) do
          # This local tree has no independent carrier or durable usage obligation.
          # Completion still requires orderly DOWN of this entire supervision root.
          CallCleanup.acknowledge(tracker, self(), :complete)
        end

      {:error, _reason} = error ->
        error
    end
  catch
    :exit, _reason -> {:error, :cleanup_unavailable}
  end
end
