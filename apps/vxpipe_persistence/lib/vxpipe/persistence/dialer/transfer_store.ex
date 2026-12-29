defmodule Vxpipe.Persistence.Dialer.TransferStore do
  @moduledoc "Consume a transfer's one dispatch opportunity before contacting the carrier."
  @behaviour Vxpipe.Calls.Dialer.Transfers

  import Ecto.Query
  alias Vxpipe.Calls.Dialer.Run
  alias Vxpipe.Persistence.Schema.{DialerRun, DialerTransfer}

  @private [log: false, telemetry_event: nil]

  @impl true
  def claim(repo, ticket) do
    query =
      from(r in DialerRun,
        where:
          r.origin == "flow_editor_dialer" and r.state == :active and
            r.run_id == ^ticket.run_id and r.tenant_key == ^ticket.tenant_id and
            r.room_id == ^ticket.room_id and r.incarnation_id == ^ticket.incarnation_id and
            r.owner == ^ticket.owner,
        select: map(r, [:state, :lease_until, :expires_at]),
        lock: "FOR SHARE"
      )

    transaction = fn ->
      with %{} = guard <- repo.one(query, @private),
           true <- Run.live?(guard, DateTime.utc_now()) do
        reserve(repo, ticket)
        guard
      else
        _ -> repo.rollback(:not_found)
      end
    end

    case repo.transaction(transaction, @private) do
      {:ok, guard} ->
        if Run.live?(guard, DateTime.utc_now()), do: {:ok, guard}, else: {:error, :not_found}

      error ->
        error
    end
  end

  defp reserve(repo, ticket) do
    row =
      Map.take(ticket, [
        :run_id,
        :operation,
        :leg_id,
        :participant_id,
        :service_id,
        :incarnation_id
      ])

    case repo.insert_all(DialerTransfer, [row], [on_conflict: :nothing] ++ @private) do
      {1, _} -> :ok
      {0, _} -> repo.rollback(:already_submitted)
    end
  end
end
