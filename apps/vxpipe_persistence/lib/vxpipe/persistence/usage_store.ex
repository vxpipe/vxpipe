defmodule Vxpipe.Persistence.UsageStore do
  @moduledoc "Ecto adapter for immutable usage observations and rebuildable effective amounts."

  @behaviour Vxpipe.Calls.UsageRepository

  import Ecto.Query

  alias Vxpipe.CallEngine.Usage.{Observation, Settlement}
  alias Vxpipe.Persistence.{UsageAmountRecord, UsageAmountWriter, UsageObservationRecord}
  alias Vxpipe.Persistence.Schema.{Call, Tenant}
  alias Vxpipe.Persistence.Schema.UsageAmount, as: StoredAmount
  alias Vxpipe.Persistence.Schema.UsageObservation, as: StoredObservation

  @impl true
  defdelegate fetch_telephony_billing_target(repo, provider, leg_id, session_id),
    to: Vxpipe.Persistence.TelephonyBillingTarget,
    as: :fetch

  @impl true
  def store_usage_observation(repo, %Observation{} = observation) do
    repo.transaction(fn ->
      with %Call{} = call <- fetch_call(repo, observation.tenant_id, observation.call_id, true),
           :ok <- storage_available(call),
           :ok <- incarnation_matches(call, observation),
           {:ok, stored, delivery} <- insert_or_deduplicate(repo, call, observation),
           {:ok, archived} <-
             UsageObservationRecord.decode(stored, observation.tenant_id, observation.call_id),
           :ok <- settle_attempt(repo, call, archived, delivery) do
        archived
      else
        nil -> repo.rollback(:call_not_found)
        {:error, %Ecto.Changeset{}} -> repo.rollback(:usage_observation_insert_failed)
        {:error, reason} -> repo.rollback(reason)
      end
    end)
  end

  @impl true
  def fetch_usage_amounts(repo, tenant_key, call_id) do
    case fetch_call(repo, tenant_key, call_id, false) do
      nil ->
        {:error, :call_not_found}

      call ->
        call.id
        |> amount_query()
        |> repo.all()
        |> decode_amounts()
    end
  end

  @impl true
  def fetch_usage_observations(repo, tenant_key, call_id) do
    case fetch_call(repo, tenant_key, call_id, false) do
      nil -> {:error, :call_not_found}
      call -> decode_call_observations(repo, call, tenant_key)
    end
  end

  defp fetch_call(repo, tenant_key, call_id, lock?) do
    query =
      from(call in Call,
        join: tenant in Tenant,
        on: tenant.id == call.tenant_id,
        where: tenant.key == ^tenant_key and call.public_id == ^call_id,
        select:
          struct(call, [
            :id,
            :public_id,
            :state,
            :gateway_cleanup_required,
            :room_id,
            :incarnation_id,
            :incarnation_binding_verified
          ])
      )

    # Keep settlement serial per call. Locking the joined tenant also blocks
    # every other call for that tenant until all amount writes finish.
    repo.one(if(lock?, do: lock(query, "FOR UPDATE OF c0"), else: query))
  end

  defp storage_available(%Call{state: state}) when state in [:admitting, :running, :ended],
    do: :ok

  defp storage_available(%Call{
         state: :failed,
         gateway_cleanup_required: true
       }),
       do: :ok

  defp storage_available(_call), do: {:error, :call_not_started}

  defp incarnation_matches(%Call{gateway_cleanup_required: true} = call, observation) do
    cond do
      call.room_id != observation.attribution.room_id ->
        {:error, :call_room_mismatch}

      is_nil(call.incarnation_id) or not call.incarnation_binding_verified or
          call.incarnation_id != observation.attribution.incarnation_id ->
        {:error, :call_incarnation_mismatch}

      true ->
        :ok
    end
  end

  defp incarnation_matches(call, observation) do
    incarnation_id = observation.attribution.incarnation_id

    if is_nil(call.incarnation_id) or call.incarnation_id == incarnation_id,
      do: :ok,
      else: {:error, :call_incarnation_mismatch}
  end

  defp insert_or_deduplicate(repo, call, observation) do
    case repo.one(
           from(stored in StoredObservation,
             where: stored.call_id == ^call.id and stored.public_id == ^observation.id
           )
         ) do
      nil ->
        with {:ok, stored} <- insert_observation(repo, call, observation) do
          {:ok, stored, :new}
        end

      stored ->
        deduplicate(stored, observation)
    end
  end

  defp insert_observation(repo, call, observation) do
    %StoredObservation{}
    |> StoredObservation.changeset(UsageObservationRecord.attributes(call.id, observation))
    |> repo.insert()
  end

  defp deduplicate(stored, observation) do
    case UsageObservationRecord.decode(stored, observation.tenant_id, observation.call_id) do
      {:ok, archived} ->
        if same_observation?(archived, observation),
          do: {:ok, stored, :retry},
          else: {:error, :usage_observation_conflict}

      {:error, _reason} = error ->
        error
    end
  end

  defp same_observation?(archived, observation) do
    # Ecto expands timestamp precision to microseconds. Retrying the original
    # millisecond observation is still the same immutable value and instant.
    DateTime.compare(archived.observed_at, observation.observed_at) == :eq and
      %{archived | observed_at: observation.observed_at} == observation
  end

  # Every settlement group and its delivery checks belong to one attempt.
  # The event ID check above stays call-wide, including for a reused ID.
  defp settle_attempt(repo, call, observation, delivery) do
    if settle?(delivery, not is_nil(observation.measurement)) do
      query =
        from(o in observation_query(call.id), where: o.attempt_id == ^observation.attempt_id)

      with {:ok, events} <-
             decode_observations(repo.all(query), observation.tenant_id, call.public_id),
           {:ok, amounts} <- Settlement.effective_amounts(events) do
        UsageAmountWriter.write(repo, call.id, observation.attempt_id, amounts)
      end
    else
      :ok
    end
  end

  @doc false
  @spec settle?(:new | :retry, boolean()) :: boolean()
  def settle?(:new, measured?), do: measured?
  def settle?(:retry, _measured?), do: true

  defp observation_query(call_id) do
    from(observation in StoredObservation,
      where: observation.call_id == ^call_id,
      order_by: [asc: observation.observed_at, asc: observation.id]
    )
  end

  defp decode_call_observations(repo, call, tenant_key) do
    decode_observations(repo.all(observation_query(call.id)), tenant_key, call.public_id)
  end

  defp decode_observations(stored, tenant_key, call_id) do
    decode(stored, &UsageObservationRecord.decode(&1, tenant_key, call_id))
  end

  defp amount_query(call_id) do
    from(amount in StoredAmount,
      where: amount.call_id == ^call_id,
      order_by: [asc: amount.component, asc: amount.public_id]
    )
  end

  defp decode_amounts(stored), do: decode(stored, &UsageAmountRecord.decode/1)

  defp decode(records, decoder) do
    Enum.reduce_while(records, {:ok, []}, fn record, {:ok, decoded} ->
      case decoder.(record) do
        {:ok, value} -> {:cont, {:ok, [value | decoded]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, decoded} -> {:ok, Enum.reverse(decoded)}
      {:error, _reason} = error -> error
    end
  end
end
