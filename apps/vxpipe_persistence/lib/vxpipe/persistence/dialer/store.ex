defmodule Vxpipe.Persistence.Dialer.Store do
  @moduledoc """
  Private editor admission. The attempt row is the only way to reserve a run.
  A partial unique index holds the slot across nodes until local cleanup finishes.
  No operation upserts a missing attempt.
  """
  @behaviour Vxpipe.Calls.Dialer.Repository

  import Ecto.Query
  alias Ecto.Changeset
  alias Vxpipe.Calls.Dialer.{Run, Scope}
  alias Vxpipe.Persistence.Schema.DialerRun

  @private [log: false, telemetry_event: nil]
  @holding Run.holding()

  @impl true
  def issue(repo, scope, draft, now) do
    if Scope.matches?(scope, draft) do
      until = Run.preparation(now)
      row = struct(DialerRun, Map.from_struct(draft))

      attrs = %{
        state: :prepared,
        editor_digest: scope.editor_digest,
        prepared_until: until,
        expires_at: until
      }

      row |> Changeset.change(attrs) |> repo.insert!(@private) |> result()
    else
      {:error, :forbidden}
    end
  end

  @impl true
  def fetch(repo, scope, id, clock) do
    now = time(clock)

    with {:ok, query} <- scoped(scope, id, now),
         {:ok, run} <- result(repo.one(where(query, [r], not r.review_replaced), @private)) do
      if DateTime.before?(time(clock), run.expires_at), do: {:ok, run}, else: {:error, :not_found}
    end
  end

  @impl true
  def reserve(repo, scope, id, owner, clock, verify \\ &trusted/1) do
    now = time(clock)

    with {:ok, query} <- scoped(scope, id, now),
         {:ok, {run, kind}} <-
           locked(repo, query, clock, verify, &reserve_row(repo, &1, owner, &2, clock)) do
      if run.reason == :preview_in_progress,
        do: {:error, :preview_in_progress},
        else: {:ok, run, kind}
    end
  end

  defp reserve_row(repo, %{state: :prepared} = row, owner, now, clock) do
    deadline = Run.deadline(now)

    changes =
      row
      |> Changeset.change(
        state: :starting,
        owner: owner,
        run_id: Ecto.UUID.generate(),
        created_at: now,
        expires_at: deadline,
        lease_until: Run.lease(now, deadline)
      )
      |> Changeset.unique_constraint(:user_id, name: :one_active_editor_dialer)

    # Commit a refusal to this same attempt. An identical delayed request
    # must not become a fresh start after the winning tab has already hung up.
    case repo.update(changes, [mode: :savepoint] ++ @private) do
      {:ok, run} ->
        # A concurrent teardown may have held the slot after our row lock.
        fresh!(repo, row, clock)
        {DialerRun.project(run), :new}

      {:error, _} ->
        {end_run(repo, row, :preview_in_progress, now), :existing}
    end
  end

  defp reserve_row(_repo, row, _, _, _), do: {DialerRun.project(row), :existing}

  @impl true
  def activate(repo, run, room, incarnation, clock, verify \\ &trusted/1) do
    now = time(clock)

    locked(repo, owned(run, now), clock, verify, fn row, now ->
      if row.state == :starting and Run.live?(row, now),
        do: persist(repo, row, state: :active, room_id: room, incarnation_id: incarnation),
        else: repo.rollback(:cancelled)
    end)
  end

  # Only the owner's first actual media connection retires previous reviews.
  # Preserve command idempotency and accounting until their original deadlines.
  @impl true
  def replace_reviews(repo, scope, run, clock, verify \\ &trusted/1) do
    with {:ok, query} <- scoped(scope, run.id, time(clock)) do
      current = where(query, [r], r.run_id == ^run.run_id and r.owner == ^run.owner)

      locked(repo, current, clock, verify, fn row, now ->
        case confirmation(row.state, Run.live?(row, now), row.media_confirmed) do
          :reject -> repo.rollback(:cancelled)
          :confirmed -> []
          :first -> retire_previous(repo, row, now, clock)
        end
      end)
    end
  end

  defp retire_previous(repo, row, now, clock) do
    # The browser can miss the entire connected interval. Record the fact
    # atomically with retirement, so even the final stop reply identifies it.
    persist(repo, row, media_confirmed: true)

    prior =
      from(r in available(now),
        where:
          r.tenant_key == ^row.tenant_key and r.user_id == ^row.user_id and
            r.session_id == ^row.session_id and r.editor_digest == ^row.editor_digest and
            r.flow_id == ^row.flow_id and r.state == :ended and not is_nil(r.run_id) and
            not r.review_replaced,
        select: r
      )

    {_, retired} = repo.update_all(prior, [set: [review_replaced: true]], @private)
    unless Run.live?(row, fresh!(repo, row, clock)), do: repo.rollback(:cancelled)
    Enum.map(retired, &DialerRun.project/1)
  end

  @doc false
  def confirmation(state, live, confirmed) do
    cond do
      state != :active or not live -> :reject
      confirmed -> :confirmed
      true -> :first
    end
  end

  @impl true
  def renew(repo, scope, id, clock, verify \\ &trusted/1) do
    now = time(clock)

    with {:ok, query} <- scoped(scope, id, now) do
      locked(repo, query, clock, verify, fn row, now ->
        if Run.live?(row, now),
          do: persist(repo, row, lease_until: Run.lease(now, row.expires_at)),
          else: repo.rollback(:lease_expired)
      end)
    end
  end

  @impl true
  def stop(repo, scope, id, reason, clock, verify \\ &trusted/1) do
    now = time(clock)

    with {:ok, query} <- scoped(scope, id, now) do
      locked(repo, query, clock, verify, fn row, now ->
        {reason, hidden} =
          case reason do
            {:leave, reason} -> {reason, retire_review?(true, row.review_replaced)}
            reason -> {reason, retire_review?(false, row.review_replaced)}
          end

        persist(repo, row, [review_replaced: hidden] ++ stop_changes(row.state, reason, now))
      end)
    end
  end

  @doc false
  def retire_review?(leaving, retired), do: leaving or retired

  defp stop_changes(:prepared, reason, now), do: [state: :ended, ended_at: now, reason: reason]

  defp stop_changes(state, reason, _) when state in [:starting, :active],
    do: [state: :stopping, reason: reason]

  defp stop_changes(_, _, _), do: []

  @impl true
  def finish(repo, run, reason, clock) do
    now = time(clock)
    locked(repo, owned(run, now), clock, &trusted/1, &end_run(repo, &1, reason, &2))
  end

  defp end_run(_repo, %{state: :ended} = row, _, _), do: DialerRun.project(row)

  defp end_run(repo, row, reason, now),
    do: persist(repo, row, state: :ended, ended_at: now, reason: row.reason || reason)

  @impl true
  def abandoned(repo, now, limit) do
    query =
      from(r in available(now),
        where: r.state in ^@holding and (r.lease_until <= ^now or r.state == :stopping),
        order_by: [asc: r.lease_until, asc: r.id],
        limit: ^limit
      )

    {:ok, Enum.map(repo.all(query, @private), &DialerRun.project/1)}
  end

  @impl true
  def next_expiration(repo) do
    query =
      from(r in DialerRun, where: r.origin == "flow_editor_dialer", select: min(r.expires_at))

    {:ok, repo.one(query, @private)}
  end

  @impl true
  def purge(repo, now, limit) do
    due =
      from(r in expired(now),
        order_by: [asc: r.expires_at, asc: r.id],
        limit: ^limit,
        select: r.id,
        lock: "FOR UPDATE SKIP LOCKED"
      )

    # A nested-loop DELETE can re-run a locking subquery for every target
    # row. Freeze the selected IDs once, or each pass can pick another batch.
    selected = from(r in "due_dialer_runs", select: r.id)

    query =
      expired(now)
      |> with_cte("due_dialer_runs", materialized: true, as: ^due)
      |> where([r], r.id in subquery(selected))

    {deleted, _} = repo.delete_all(query, @private)
    {:ok, deleted}
  end

  defp expired(now),
    do: from(r in DialerRun, where: r.origin == "flow_editor_dialer" and r.expires_at <= ^now)

  defp available(now),
    do: from(r in DialerRun, where: r.origin == "flow_editor_dialer" and r.expires_at > ^now)

  defp scoped(scope, id, now) do
    with {:ok, uuid} <- Ecto.UUID.cast(id), true <- uuid == id do
      {:ok,
       from(r in available(now),
         where:
           r.id == ^uuid and r.tenant_key == ^scope.tenant_key and r.flow_id == ^scope.flow_id and
             r.revision == ^scope.revision and r.user_id == ^scope.user_id and
             r.session_id == ^scope.session_id and r.editor_digest == ^scope.editor_digest
       )}
    else
      _ -> {:error, :not_found}
    end
  end

  defp owned(run, now) do
    from(r in available(now),
      where:
        r.id == ^run.id and r.run_id == ^run.run_id and r.owner == ^run.owner and
          r.tenant_key == ^run.draft.tenant_key and r.user_id == ^run.draft.user_id
    )
  end

  defp fresh!(repo, row, clock) do
    now = time(clock)
    if DateTime.before?(now, row.expires_at), do: now, else: repo.rollback(:not_found)
  end

  # Trusted server cleanup and direct storage operations need no browser.
  # Editor mutations recheck identity only after obtaining the run lock.
  defp trusted(_run), do: :ok

  defp locked(repo, query, clock, verify, operation) do
    repo.transaction(
      fn ->
        case repo.one(lock(query, "FOR UPDATE"), @private) do
          nil ->
            repo.rollback(:not_found)

          row ->
            case verify.(DialerRun.project(row)) do
              :ok -> operation.(row, fresh!(repo, row, clock))
              {:error, reason} -> repo.rollback(reason)
            end
        end
      end,
      @private
    )
  end

  defp persist(repo, row, changes) do
    row |> Changeset.change(changes) |> repo.update!(@private) |> DialerRun.project()
  end

  defp time(%DateTime{} = value), do: value
  defp time(clock), do: clock.()

  defp result(nil), do: {:error, :not_found}
  defp result(row), do: {:ok, DialerRun.project(row)}
end
