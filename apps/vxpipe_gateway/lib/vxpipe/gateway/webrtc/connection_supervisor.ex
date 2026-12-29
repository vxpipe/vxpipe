defmodule Vxpipe.Gateway.WebRTC.ConnectionSupervisor do
  @moduledoc false

  use DynamicSupervisor

  alias ExWebRTC.SessionDescription
  alias Vxpipe.Gateway.{Id, Session}
  alias Vxpipe.Gateway.WebRTC.{Connection, ConnectionIncarnationSupervisor}

  def start_link(_options) do
    DynamicSupervisor.start_link(__MODULE__, :ok, name: __MODULE__)
  end

  @impl true
  def init(:ok), do: DynamicSupervisor.init(strategy: :one_for_one)

  def accept_offer(session_id, %SessionDescription{} = offer, options) do
    with {:ok, session} <- Session.claim(session_id, Keyword.get(options, :dialer_proof)) do
      case start_connection(session, options) do
        {:ok, connection_id, incarnation} ->
          case bind_offer(session, connection_id, incarnation, offer) do
            {:ok, answer} ->
              {:ok, connection_id, answer}

            {:error, _reason} = error ->
              _ = DynamicSupervisor.terminate_child(__MODULE__, incarnation)
              Session.abandon(session_id)
              error
          end

        {:error, _reason} = error ->
          Session.abandon(session_id)
          error
      end
    end
  end

  def add_ice_candidates(connection_id, candidates) do
    Connection.add_ice_candidates(connection_id, candidates)
  end

  defp start_connection(session, options) do
    connection_id = Id.generate(:connection)

    child_options = [
      connection_id: connection_id,
      probe_owner: Keyword.get(options, :probe_owner),
      session: session,
      ice_servers: Keyword.get(options, :ice_servers, []),
      audio_jitter_latency_ms: Keyword.get(options, :audio_jitter_latency_ms, 200),
      candidate_gathering_timeout_ms:
        Keyword.get(options, :candidate_gathering_timeout_ms, 1_000),
      maximum_audio_packets: Keyword.get(options, :maximum_audio_packets, 500)
    ]

    case DynamicSupervisor.start_child(
           __MODULE__,
           {ConnectionIncarnationSupervisor, child_options}
         ) do
      {:ok, incarnation} when is_pid(incarnation) -> {:ok, connection_id, incarnation}
      :ignore -> {:error, :connection_start_failed}
      {:error, _reason} -> {:error, :connection_start_failed}
    end
  end

  defp bind_offer(%{dialer: nil} = session, id, incarnation, offer) do
    with :ok <- Session.bind_connection(session.session_id, incarnation),
         do: negotiate(id, offer)
  end

  # Keep the private claimant and deadline in force through ICE gathering.
  # The session is monitored by the connection even before this handoff.
  defp bind_offer(session, id, incarnation, offer) do
    with {:ok, answer} <- negotiate(id, offer),
         :ok <- Session.bind_connection(session.session_id, incarnation),
         do: {:ok, answer}
  end

  defp negotiate(id, offer) do
    case safe_negotiate(id, offer) do
      {:ok, answer} -> {:ok, answer}
      {:error, _} -> {:error, :connection_start_failed}
    end
  end

  defp safe_negotiate(connection_id, offer) do
    Connection.negotiate(connection_id, offer)
  catch
    :exit, _reason -> {:error, :connection_stopped}
  end
end
