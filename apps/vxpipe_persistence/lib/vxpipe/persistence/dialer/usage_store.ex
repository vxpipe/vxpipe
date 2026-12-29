defmodule Vxpipe.Persistence.Dialer.UsageStore do
  @moduledoc "Typed provider evidence for one admitted run. It is erased by the run's foreign key."
  @behaviour Vxpipe.Calls.Dialer.Usage

  import Ecto.Query
  alias Vxpipe.CallEngine.Usage.Observation
  alias Vxpipe.Persistence.Schema.{DialerObservation, DialerRun}
  alias Vxpipe.Persistence.UsageObservationRecord
  @private [log: false, telemetry_event: nil]

  @impl true
  def store_usage_observation(repo, %Observation{} = observation) do
    target = run(observation.tenant_id, observation.call_id, observation.attribution)

    repo.transaction(
      fn ->
        with %DialerRun{} = owner <- repo.one(lock(target, "FOR SHARE"), @private),
             true <- DateTime.before?(DateTime.utc_now(), owner.expires_at) do
          saved = insert(repo, observation)
          fresh!(repo, owner)
          saved
        else
          _ -> repo.rollback(:not_found)
        end
      end,
      @private
    )
  end

  defp insert(repo, observation) do
    attrs = UsageObservationRecord.attributes(observation.call_id, observation)
    changeset = Ecto.Changeset.cast(%DialerObservation{}, attrs, Map.keys(attrs))

    repo.insert!(
      changeset,
      [on_conflict: :nothing, conflict_target: [:call_id, :public_id]] ++ @private
    )

    saved =
      repo.get_by!(
        DialerObservation,
        [call_id: observation.call_id, public_id: observation.id],
        @private
      )

    stored = decode(repo, saved, observation.tenant_id)

    if DateTime.compare(stored.observed_at, observation.observed_at) == :eq and
         %{stored | observed_at: observation.observed_at} == observation,
       do: stored,
       else: repo.rollback(:usage_observation_conflict)
  end

  @impl true
  def observations(repo, run) do
    target =
      from(r in run(run.draft.tenant_key, run.run_id, run),
        where: r.user_id == ^run.draft.user_id and r.id == ^run.id,
        lock: "FOR SHARE"
      )

    repo.transaction(
      fn ->
        case repo.one(target, @private) do
          nil ->
            repo.rollback(:not_found)

          row ->
            fresh!(repo, row)

            query =
              from(o in DialerObservation,
                where: o.call_id == ^row.run_id,
                order_by: [asc: o.observed_at, asc: o.id]
              )

            evidence = repo.all(query, @private) |> Enum.map(&decode(repo, &1, row.tenant_key))
            fresh!(repo, row)
            %{reason: row.reason, observations: evidence}
        end
      end,
      @private
    )
  end

  defp fresh!(repo, row) do
    unless DateTime.before?(DateTime.utc_now(), row.expires_at), do: repo.rollback(:not_found)
  end

  defp run(tenant, call, identity) do
    from(r in DialerRun,
      where:
        r.origin == "flow_editor_dialer" and r.tenant_key == ^tenant and r.run_id == ^call and
          r.room_id == ^identity.room_id and r.incarnation_id == ^identity.incarnation_id and
          r.expires_at > ^DateTime.utc_now()
    )
  end

  defp decode(repo, row, tenant) do
    case UsageObservationRecord.decode(row, tenant, row.call_id) do
      {:ok, value} -> value
      {:error, reason} -> repo.rollback(reason)
    end
  end
end
