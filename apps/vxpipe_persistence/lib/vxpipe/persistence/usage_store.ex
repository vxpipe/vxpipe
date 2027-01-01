defmodule Vxpipe.Persistence.UsageStore do
  @moduledoc "Ecto adapter for immutable usage observations and rebuildable effective amounts."

  @behaviour Vxpipe.Calls.UsageRepository

  import Ecto.Query

  alias Vxpipe.CallEngine.Usage.{Observation, Settlement}
  alias Vxpipe.Persistence.{UsageAmountRecord, UsageObservationRecord}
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
           {:ok, stored} <- insert_or_deduplicate(repo, call, observation),
           {:ok, archived} <-
             UsageObservationRecord.decode(stored, observation.tenant_id, observation.call_id),
           :ok <- rebuild_amounts(repo, call, observation.tenant_id) do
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
        select: call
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
      nil -> insert_observation(repo, call, observation)
      stored -> deduplicate(stored, observation)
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
          do: {:ok, stored},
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

  defp rebuild_amounts(repo, call, tenant_key) do
    with {:ok, observations} <- decode_call_observations(repo, call, tenant_key),
         {:ok, amounts} <- Settlement.effective_amounts(observations) do
      reconcile_amounts(repo, call.id, amounts)
    end
  end

  defp decode_call_observations(repo, call, tenant_key) do
    stored =
      repo.all(
        from(observation in StoredObservation,
          where: observation.call_id == ^call.id,
          order_by: [asc: observation.observed_at, asc: observation.id]
        )
      )

    decode_observations(stored, tenant_key, call.public_id)
  end

  defp decode_observations(stored, tenant_key, call_id) do
    decode(stored, &UsageObservationRecord.decode(&1, tenant_key, call_id))
  end

  # Recompute even on replay so a retry can repair missing or stale amounts.
  # The public ID identifies a settlement group within this call.
  defp reconcile_amounts(repo, call_id, amounts) do
    existing = Map.new(repo.all(amount_query(call_id)), &{&1.public_id, &1})
    desired = Enum.map(amounts, &UsageAmountRecord.attributes(call_id, &1))
    obsolete = Map.keys(existing) -- Enum.map(desired, & &1.public_id)

    with :ok <- delete_obsolete(repo, call_id, obsolete) do
      Enum.reduce_while(desired, :ok, fn attributes, :ok ->
        stored = Map.get(existing, attributes.public_id, %StoredAmount{})

        case persist_amount(repo, stored, attributes) do
          {:ok, _amount} -> {:cont, :ok}
          {:error, _changeset} -> {:halt, {:error, :usage_amount_insert_failed}}
        end
      end)
    end
  end

  defp delete_obsolete(_repo, _call_id, []), do: :ok

  defp delete_obsolete(repo, call_id, ids) do
    query =
      from(amount in StoredAmount,
        where: amount.call_id == ^call_id and amount.public_id in ^ids
      )

    case repo.delete_all(query) do
      {_count, nil} -> :ok
      _unexpected -> {:error, :usage_amount_delete_failed}
    end
  end

  defp persist_amount(repo, stored, attributes) do
    changeset =
      stored
      |> StoredAmount.changeset(attributes)
      |> preserve_precision(stored.quantity, attributes.quantity)

    if changeset.valid? do
      case amount_write(not is_nil(stored.id), changeset.changes != %{}) do
        :insert -> repo.insert(changeset)
        :update -> repo.update(changeset)
        :keep -> {:ok, stored}
      end
    else
      {:error, changeset}
    end
  end

  # Ecto treats equal decimals with different scales as unchanged. Published
  # charges retain the provider's precision, including trailing zeros.
  defp preserve_precision(changeset, %Decimal{exp: old}, %Decimal{exp: new} = value)
       when old != new,
       do: Ecto.Changeset.force_change(changeset, :quantity, value)

  defp preserve_precision(changeset, _stored, _desired), do: changeset

  @doc false
  @spec amount_write(boolean(), boolean()) :: :insert | :update | :keep
  def amount_write(false, _changed?), do: :insert
  def amount_write(true, true), do: :update
  def amount_write(true, false), do: :keep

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
