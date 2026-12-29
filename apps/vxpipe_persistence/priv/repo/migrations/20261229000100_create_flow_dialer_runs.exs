defmodule Vxpipe.Persistence.Repo.Migrations.CreateFlowDialerRuns do
  use Ecto.Migration

  def change do
    create table(:flow_dialer_runs, primary_key: false) do
      add(:id, :uuid, primary_key: true)
      add(:origin, :text, null: false, default: "flow_editor_dialer")
      add(:tenant_key, :text, null: false)
      add(:user_id, :uuid, null: false)
      add(:session_id, :uuid, null: false)
      add(:editor_digest, :binary, null: false)
      add(:flow_id, :text, null: false)
      add(:revision, :integer, null: false)
      add(:source_digest, :text, null: false)
      add(:binding_digest, :binary, null: false)
      add(:max_duration_ms, :integer, null: false)
      add(:caller_number, :text)
      add(:state, :text, null: false)
      add(:prepared_until, :utc_datetime_usec, null: false)
      add(:expires_at, :utc_datetime_usec, null: false)
      add(:created_at, :utc_datetime_usec)
      add(:lease_until, :utc_datetime_usec)
      add(:ended_at, :utc_datetime_usec)
      add(:reason, :text)
      add(:owner, :text)
      add(:run_id, :uuid)
      add(:room_id, :text)
      add(:incarnation_id, :text)
    end

    create(
      constraint(:flow_dialer_runs, :private_dialer_only, check: "origin = 'flow_editor_dialer'")
    )

    create(
      constraint(:flow_dialer_runs, :dialer_deadline,
        check: """
        (run_id IS NULL AND created_at IS NULL AND expires_at = prepared_until AND state IN ('prepared', 'ended'))
        OR (run_id IS NOT NULL AND created_at IS NOT NULL AND created_at < prepared_until
            AND expires_at = created_at + interval '1 hour' AND owner IS NOT NULL
            AND lease_until IS NOT NULL AND lease_until <= expires_at AND state IN ('starting', 'active', 'stopping', 'ended'))
        """
      )
    )

    create(
      unique_index(:flow_dialer_runs, [:tenant_key, :user_id],
        where: "state IN ('starting', 'active', 'stopping')",
        name: :one_active_editor_dialer
      )
    )

    create(unique_index(:flow_dialer_runs, [:run_id]))
    create(index(:flow_dialer_runs, [:expires_at]))

    create(
      index(:flow_dialer_runs, [:lease_until],
        where: "state IN ('starting', 'active', 'stopping')"
      )
    )
  end
end
