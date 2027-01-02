defmodule Vxpipe.Persistence.AudioQualityStore do
  @moduledoc "One cumulative row per stream. Writes never take the call's history lock."
  import Ecto.Query
  alias Vxpipe.Persistence.ArchiveBinding
  alias Vxpipe.Persistence.Schema.{AudioQuality, Call, Tenant}

  @snapshot_fields Vxpipe.CallEngine.AudioQuality.fields() -- [:sequence, :partial, :final]

  def store(repo, record) do
    with {:ok, _binding} <- append(repo, record, nil), do: :ok
  end

  def append(repo, record, stream) do
    with {:ok, binding} <- verify(repo, record, stream),
         :ok <- upsert(repo, binding.row_id, record.snapshot, record.observed_at) do
      {:ok, binding}
    end
  end

  defp verify(repo, record, nil) do
    with {:ok, call} <- call(repo, record.tenant_key, record.call_id),
         :ok <- matches_call(call, record) do
      {:ok, ArchiveBinding.new(repo, call, record.tenant_key)}
    end
  end

  defp verify(repo, record, %ArchiveBinding{} = binding) do
    # The first lookup accepts equivalent UUID spellings. Keep that contract
    # when checking a cached row, skipping the cast for the usual exact match.
    record =
      if binding.call_id == record.call_id do
        record
      else
        case Ecto.UUID.cast(record.call_id) do
          {:ok, id} -> %{record | call_id: id}
          :error -> record
        end
      end

    with :ok <- ArchiveBinding.check(binding, repo, record), do: {:ok, binding}
  end

  def fetch(repo, tenant_key, call_id, limit) when limit in 1..129 do
    with {:ok, call} <- call(repo, tenant_key, call_id) do
      streams =
        from(stream in AudioQuality,
          where: stream.call_id == ^call.id,
          order_by: [desc: stream.observed_at, desc: stream.id],
          limit: ^limit
        )
        |> repo.all()
        |> Enum.map(&decode/1)

      live_room =
        if call.state in [:admitting, :running] and call.incarnation_binding_verified do
          {call.public_id, call.room_id, call.incarnation_id}
        end

      {:ok, %{ended: call.state in [:ended, :failed], streams: streams, live_room: live_room}}
    end
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :repository_unavailable}
  end

  defp call(repo, tenant_key, call_id) do
    with {:ok, id} <- Ecto.UUID.cast(call_id),
         %{} = call <-
           repo.one(
             from(c in Call,
               join: t in Tenant,
               on: t.id == c.tenant_id,
               where: c.public_id == ^id and t.key == ^tenant_key,
               select:
                 struct(c, [
                   :id,
                   :public_id,
                   :state,
                   :room_id,
                   :incarnation_id,
                   :incarnation_binding_verified
                 ])
             )
           ) do
      {:ok, call}
    else
      _ -> {:error, :call_not_found}
    end
  end

  defp matches_call(call, record) do
    cond do
      call.room_id != record.room_id ->
        {:error, :call_room_mismatch}

      not call.incarnation_binding_verified or call.incarnation_id != record.incarnation_id ->
        {:error, :call_incarnation_mismatch}

      not accepts_state?(call.state) ->
        {:error, :call_not_started}

      true ->
        :ok
    end
  end

  @doc false
  def accepts_state?(state), do: state in [:admitting, :running, :ended, :failed]

  defp upsert(repo, call_id, snapshot, observed_at) do
    row = %{
      call_id: call_id,
      stream_key: JSON.encode!(Vxpipe.CallEngine.AudioQuality.stream_key(snapshot)),
      sequence: snapshot.sequence,
      final: snapshot.final,
      partial: snapshot.partial or snapshot.sequence > 1,
      snapshot: Map.take(snapshot, @snapshot_fields),
      observed_at: observed_at
    }

    # Evaluate the sequence guard and sticky coverage flag under the same row
    # lock. Retrying an older delivery cannot refresh the observation time.
    advance =
      from(prior in AudioQuality,
        where: not prior.final and prior.sequence < ^snapshot.sequence,
        update: [
          set: [
            sequence: ^snapshot.sequence,
            final: ^snapshot.final,
            partial:
              prior.partial or ^snapshot.partial or prior.sequence + 1 < ^snapshot.sequence,
            snapshot: ^row.snapshot,
            observed_at: ^observed_at
          ]
        ]
      )

    repo.insert_all(AudioQuality, [row],
      conflict_target: [:call_id, :stream_key],
      on_conflict: advance
    )

    :ok
  end

  defp decode(row) do
    fields = Map.new(@snapshot_fields, &{&1, Map.get(row.snapshot, Atom.to_string(&1))})

    snapshot =
      Map.merge(fields, %{sequence: row.sequence, partial: row.partial, final: row.final})

    %{observed_at: row.observed_at, snapshot: snapshot}
  end
end
