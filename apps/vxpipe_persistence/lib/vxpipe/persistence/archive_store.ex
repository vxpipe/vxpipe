defmodule Vxpipe.Persistence.ArchiveStore do
  @moduledoc "Ecto adapter for immutable private call-history projections."

  @behaviour Vxpipe.Calls.ArchiveRepository

  import Ecto.Query

  alias Vxpipe.Calls.{CallFact, VariableSnapshot, VariableSnapshotHistory}

  alias Vxpipe.Persistence.{
    ArchiveBinding,
    ArchiveRecordCodec,
    CallEndProjection,
    CallIncarnationBinding,
    OutgoingLifecycleProjection
  }

  alias Vxpipe.Persistence.Schema.{Call, Tenant}
  alias Vxpipe.Persistence.Schema.CallFact, as: StoredFact
  alias Vxpipe.Persistence.Schema.VariableSnapshot, as: StoredSnapshot

  @impl true
  defdelegate store_audio_quality(repo, record),
    to: Vxpipe.Persistence.AudioQualityStore,
    as: :store

  @impl true
  defdelegate append_audio_quality(repo, record, stream),
    to: Vxpipe.Persistence.AudioQualityStore,
    as: :append

  @impl true
  defdelegate fetch_audio_quality(repo, tenant_key, call_id, limit),
    to: Vxpipe.Persistence.AudioQualityStore,
    as: :fetch

  @impl true
  def store_call_fact(repo, %CallFact{} = fact) do
    with {:ok, archived, _binding} <- append_archive_record(repo, fact, nil), do: {:ok, archived}
  end

  @impl true
  def append_archive_record(repo, record, nil), do: store_locked(repo, record)

  def append_archive_record(repo, record, %ArchiveBinding{} = binding) do
    with :ok <- ArchiveBinding.check(binding, repo, record) do
      if is_struct(record, CallFact) and not OutgoingLifecycleProjection.required?(record.kind) do
        with {:ok, archived} <- insert_fact(repo, binding.row_id, record),
             do: {:ok, archived, binding}
      else
        store_locked(repo, record)
      end
    end
  end

  # Only return a binding to the subscriber once the first record has committed.
  defp store_locked(repo, record) do
    result =
      repo.transaction(fn ->
        with %Call{} = call <- lock_call(repo, record),
             :ok <- archive_available(call, record),
             :ok <- matching_room(call, record),
             {:ok, call} <- CallIncarnationBinding.bind(repo, call, record.incarnation_id),
             {:ok, archived} <- store_record(repo, call, record) do
          {archived, ArchiveBinding.new(repo, call, record.tenant_key)}
        else
          nil ->
            repo.rollback(:call_not_found)

          {:error, %Ecto.Changeset{}} when is_struct(record, VariableSnapshot) ->
            repo.rollback(:variable_snapshot_insert_failed)

          {:error, %Ecto.Changeset{}} ->
            repo.rollback(:call_fact_insert_failed)

          {:error, reason} ->
            repo.rollback(reason)
        end
      end)

    with {:ok, {archived, binding}} <- result, do: {:ok, archived, binding}
  end

  defp store_record(repo, call, %CallFact{} = fact) do
    with {:ok, archived} <- insert_fact(repo, call.id, fact),
         {:ok, call} <- OutgoingLifecycleProjection.apply(repo, call, fact),
         {:ok, _call} <- CallEndProjection.apply(repo, call, fact) do
      {:ok, archived}
    end
  end

  defp store_record(repo, call, %VariableSnapshot{} = snapshot) do
    with {:ok, stored} <- insert_or_deduplicate(repo, call, snapshot),
         {:ok, _call} <- advance_latest(repo, call, stored) do
      to_variable_snapshot(stored, snapshot.tenant_key, call.public_id)
    end
  end

  @impl true
  def fetch_call_facts(repo, tenant_key, call_id) do
    query =
      from(call in Call,
        join: tenant in Tenant,
        on: tenant.id == call.tenant_id,
        where: tenant.key == ^tenant_key and call.public_id == ^call_id,
        select: call
      )

    case repo.one(query) do
      nil ->
        {:error, :call_not_found}

      call ->
        call.id
        |> fact_query()
        |> repo.all()
        |> convert_facts(tenant_key, call_id)
    end
  end

  @impl true
  def store_variable_snapshot(repo, %VariableSnapshot{} = snapshot) do
    with {:ok, archived, _binding} <- append_archive_record(repo, snapshot, nil),
         do: {:ok, archived}
  end

  @impl true
  def fetch_variable_snapshots(repo, tenant_key, call_id) do
    query =
      from(call in Call,
        join: tenant in Tenant,
        on: tenant.id == call.tenant_id,
        where: tenant.key == ^tenant_key and call.public_id == ^call_id,
        select: call
      )

    case repo.one(query) do
      nil ->
        {:error, :call_not_found}

      call ->
        snapshots =
          repo.all(
            from(snapshot in StoredSnapshot,
              where: snapshot.call_id == ^call.id,
              order_by: [
                asc: snapshot.global_revision,
                asc: snapshot.occurred_at,
                asc: snapshot.id
              ]
            )
          )

        with {:ok, snapshots} <- convert_snapshots(snapshots, tenant_key, call_id),
             {:ok, latest} <- fetch_latest(repo, call, tenant_key, call_id) do
          {:ok, %VariableSnapshotHistory{snapshots: snapshots, latest: latest}}
        end
    end
  end

  defp lock_call(repo, record) do
    repo.one(
      from(call in Call,
        join: tenant in Tenant,
        on: tenant.id == call.tenant_id,
        where: tenant.key == ^record.tenant_key and call.public_id == ^record.call_id,
        lock: "FOR UPDATE OF c0"
      )
    )
  end

  defp fact_query(call_id) do
    from(fact in StoredFact,
      where: fact.call_id == ^call_id,
      order_by: [asc: fact.sequence, asc: fact.occurred_at, asc: fact.id]
    )
  end

  defp archive_available(
         %Call{
           state: :failed,
           started_at: nil,
           gateway_cleanup_required: true,
           hangup_requested_at: %DateTime{}
         },
         %CallFact{kind: :archive_stream_closed}
       ),
       do: :ok

  defp archive_available(%Call{state: :failed} = call, _record) do
    case Vxpipe.Persistence.ResolvedPlanCodec.decode(call.resolved_plan) do
      {:ok, %{direction: :outgoing}} -> :ok
      _other -> {:error, :call_not_started}
    end
  end

  defp archive_available(%Call{state: state}, _record)
       when state in [:admitting, :running, :ended],
       do: :ok

  defp archive_available(_call, _record), do: {:error, :call_not_started}

  defp matching_room(%Call{room_id: room_id}, %{room_id: room_id}), do: :ok
  defp matching_room(%Call{}, _record), do: {:error, :call_room_mismatch}

  defp insert_fact(repo, call_id, fact) do
    changeset = fact_changeset(call_id, fact)

    # Validate the stored representation before a single-statement append commits.
    with {:ok, stored} <- Ecto.Changeset.apply_action(changeset, :insert),
         {:ok, archived} <- to_call_fact(stored, fact.tenant_key, fact.call_id) do
      # Only a skipped insert has no generated ID. A reused sequence under
      # another event ID still fails its own unique constraint.
      case repo.insert(changeset, on_conflict: :nothing, conflict_target: [:call_id, :public_id]) do
        {:ok, %StoredFact{id: nil}} ->
          deduplicate_fact(repo, call_id, fact)

        {:ok, _stored} ->
          {:ok, archived}

        {:error, changeset} ->
          if sequence_conflict?(changeset),
            do: {:error, :call_fact_sequence_conflict},
            else: {:error, :call_fact_insert_failed}
      end
    else
      {:error, %Ecto.Changeset{}} -> {:error, :call_fact_insert_failed}
      {:error, reason} -> {:error, reason}
    end
  end

  defp deduplicate_fact(repo, call_id, fact) do
    stored = repo.get_by!(StoredFact, call_id: call_id, public_id: fact.id)

    with {:ok, archived} <- to_call_fact(stored, fact.tenant_key, fact.call_id) do
      # PostgreSQL returns six fractional digits even when the producer used milliseconds.
      if DateTime.compare(archived.occurred_at, fact.occurred_at) == :eq and
           %{archived | occurred_at: fact.occurred_at} === fact do
        {:ok, archived}
      else
        {:error, :call_fact_conflict}
      end
    end
  end

  defp fact_changeset(call_id, fact) do
    StoredFact.changeset(%StoredFact{}, %{
      public_id: fact.id,
      call_id: call_id,
      kind: Atom.to_string(fact.kind),
      sequence: fact.sequence,
      room_id: fact.room_id,
      incarnation_id: fact.incarnation_id,
      participant_id: fact.participant_id,
      activation_id: fact.activation_id,
      source_participant_id: fact.source_participant_id,
      connection_id: fact.connection_id,
      command_id: fact.command_id,
      correlation_id: fact.correlation_id,
      tool_call_id: fact.tool_call_id,
      public_sequence: fact.public_sequence,
      occurred_at: fact.occurred_at,
      source_policy: fact.source_policy,
      payload: fact.payload
    })
  end

  defp to_call_fact(stored, tenant_key, call_id) do
    ArchiveRecordCodec.call_fact(stored, tenant_key, call_id)
  end

  defp convert_facts(facts, tenant_key, call_id) do
    ArchiveRecordCodec.call_facts(facts, tenant_key, call_id)
  end

  defp insert_or_deduplicate(repo, call, snapshot) do
    case repo.one(
           from(stored in StoredSnapshot,
             where: stored.call_id == ^call.id and stored.public_id == ^snapshot.id
           )
         ) do
      nil -> insert_snapshot(repo, call, snapshot)
      stored -> deduplicate(stored, snapshot, snapshot.tenant_key, call.public_id)
    end
  end

  defp insert_snapshot(repo, call, snapshot) do
    case repo.insert(snapshot_changeset(call, snapshot)) do
      {:ok, stored} ->
        {:ok, stored}

      {:error, changeset} ->
        if revision_conflict?(changeset),
          do: {:error, :variable_snapshot_revision_conflict},
          else: {:error, changeset}
    end
  end

  defp deduplicate(stored, snapshot, tenant_key, call_id) do
    case to_variable_snapshot(stored, tenant_key, call_id) do
      {:ok, ^snapshot} -> {:ok, stored}
      {:ok, _different} -> {:error, :variable_snapshot_conflict}
      {:error, _reason} = error -> error
    end
  end

  defp advance_latest(repo, call, stored) do
    current_revision =
      case call.latest_variables_snapshot_id do
        nil ->
          nil

        id ->
          repo.one(
            from(snapshot in StoredSnapshot,
              where: snapshot.id == ^id,
              select: snapshot.global_revision
            )
          )
      end

    if is_nil(current_revision) or stored.global_revision > current_revision do
      call
      |> Call.latest_variables_snapshot_changeset(stored.id)
      |> repo.update()
    else
      {:ok, call}
    end
  end

  defp snapshot_changeset(call, snapshot) do
    StoredSnapshot.changeset(%StoredSnapshot{}, %{
      public_id: snapshot.id,
      call_id: call.id,
      kind: snapshot.kind,
      room_id: snapshot.room_id,
      incarnation_id: snapshot.incarnation_id,
      global_revision: snapshot.global_revision,
      sections: encode_sections(snapshot.sections),
      source_policy: snapshot.source_policy,
      command_id: snapshot.command_id,
      participant_id: snapshot.participant_id,
      activation_id: snapshot.activation_id,
      source_participant_id: snapshot.source_participant_id,
      correlation_id: snapshot.correlation_id,
      source: snapshot.source,
      event_id: snapshot.event_id,
      changed_paths: snapshot.changed_paths && %{"paths" => snapshot.changed_paths},
      request_id: snapshot.request_id,
      success: snapshot.success,
      changed_paths_by_section: snapshot.changed_paths_by_section,
      section: snapshot.section,
      section_revision: snapshot.section_revision,
      occurred_at: snapshot.occurred_at
    })
  end

  defp encode_sections(sections) do
    Map.new(sections, fn {name, section} ->
      {name, %{"revision" => section.revision, "value" => section.value}}
    end)
  end

  defp to_variable_snapshot(stored, tenant_key, call_id) do
    ArchiveRecordCodec.variable_snapshot(stored, tenant_key, call_id)
  end

  defp convert_snapshots(snapshots, tenant_key, call_id) do
    ArchiveRecordCodec.variable_snapshots(snapshots, tenant_key, call_id)
  end

  defp fetch_latest(_repo, %Call{latest_variables_snapshot_id: nil}, _tenant_key, _call_id),
    do: {:ok, nil}

  defp fetch_latest(repo, call, tenant_key, call_id) do
    case repo.get(StoredSnapshot, call.latest_variables_snapshot_id) do
      nil -> {:error, :latest_variable_snapshot_not_found}
      stored -> to_variable_snapshot(stored, tenant_key, call_id)
    end
  end

  defp revision_conflict?(changeset) do
    Enum.any?(changeset.errors, fn
      {_field, {_message, options}} ->
        Keyword.get(options, :constraint_name) ==
          "call_variable_snapshots_call_incarnation_revision_index"
    end)
  end

  defp sequence_conflict?(changeset) do
    Enum.any?(changeset.errors, fn
      {_field, {_message, options}} ->
        Keyword.get(options, :constraint_name) ==
          "call_facts_call_incarnation_sequence_index"
    end)
  end
end
