defmodule Vxpipe.Persistence.UsageAmountWriter do
  @moduledoc false

  import Ecto.Query

  alias Vxpipe.Persistence.Schema.UsageAmount
  alias Vxpipe.Persistence.UsageAmountRecord

  def write(repo, call_id, attempt_id, amounts) do
    rows = Enum.map(amounts, &UsageAmountRecord.attributes(call_id, &1))

    with :ok <- remove_obsolete(repo, call_id, attempt_id, rows) do
      Enum.reduce_while(rows, :ok, fn row, :ok ->
        case upsert(repo, row) do
          {:ok, _amount} -> {:cont, :ok}
          {:error, _changeset} -> {:halt, {:error, :usage_amount_insert_failed}}
        end
      end)
    end
  end

  # A previous release may have derived a different public ID. Keep old and
  # new keys from counting the same amount twice, even on a fresh delivery.
  defp remove_obsolete(repo, call_id, attempt_id, rows) do
    ids = Enum.map(rows, & &1.public_id)

    query =
      from(a in UsageAmount,
        where: a.call_id == ^call_id and a.attempt_id == ^attempt_id and a.public_id not in ^ids
      )

    case repo.delete_all(query) do
      {_count, nil} -> :ok
      _unexpected -> {:error, :usage_amount_delete_failed}
    end
  end

  # A matching, unchanged row makes the conflict guard return no record.
  # The caller only needs to know whether the write succeeded.
  defp upsert(repo, row) do
    %UsageAmount{}
    |> UsageAmount.changeset(row)
    |> repo.insert(
      conflict_target: [:call_id, :public_id],
      on_conflict: update_if_changed(),
      allow_stale: true
    )
  end

  # Compare nullable fields safely and preserve reported precision. Numeric
  # equality alone would leave 0.01 in place after a correction to 0.0100.
  defp update_if_changed do
    from(a in UsageAmount,
      where:
        fragment(
          """
          ROW(?, ?, ?, ?, ?, ?, ?, ?::text, ?, ?, ?, ?, ?)
          IS DISTINCT FROM
          ROW(EXCLUDED.attempt_id, EXCLUDED.capability, EXCLUDED.provider,
              EXCLUDED.attribution, EXCLUDED.component, EXCLUDED.unit, EXCLUDED.currency,
              EXCLUDED.quantity::text, EXCLUDED.mode, EXCLUDED.status, EXCLUDED.provenance,
              EXCLUDED.included_in, EXCLUDED.observation_ids)
          """,
          a.attempt_id,
          a.capability,
          a.provider,
          a.attribution,
          a.component,
          a.unit,
          a.currency,
          a.quantity,
          a.mode,
          a.status,
          a.provenance,
          a.included_in,
          a.observation_ids
        ),
      update: [
        set: [
          attempt_id: fragment("EXCLUDED.attempt_id"),
          capability: fragment("EXCLUDED.capability"),
          provider: fragment("EXCLUDED.provider"),
          attribution: fragment("EXCLUDED.attribution"),
          component: fragment("EXCLUDED.component"),
          unit: fragment("EXCLUDED.unit"),
          currency: fragment("EXCLUDED.currency"),
          quantity: fragment("EXCLUDED.quantity"),
          mode: fragment("EXCLUDED.mode"),
          status: fragment("EXCLUDED.status"),
          provenance: fragment("EXCLUDED.provenance"),
          included_in: fragment("EXCLUDED.included_in"),
          observation_ids: fragment("EXCLUDED.observation_ids"),
          updated_at: fragment("EXCLUDED.updated_at")
        ]
      ]
    )
  end
end
