defmodule Vxpipe.Persistence.Repo.Migrations.CreateFlowDialerTransfers do
  use Ecto.Migration

  def change do
    create table(:flow_dialer_transfers, primary_key: false) do
      add(:leg_id, :text, primary_key: true)

      add(
        :run_id,
        references(:flow_dialer_runs, column: :run_id, type: :uuid, on_delete: :delete_all),
        null: false
      )

      add(:operation, :binary, null: false)
      add(:participant_id, :text, null: false)
      add(:service_id, :text, null: false)
      add(:incarnation_id, :text, null: false)
    end

    create(unique_index(:flow_dialer_transfers, [:run_id, :operation]))

    create(
      constraint(:flow_dialer_transfers, :valid_private_transfer,
        check:
          "octet_length(operation) = 32 AND leg_id <> '' AND service_id <> '' AND participant_id <> '' AND incarnation_id <> ''"
      )
    )
  end
end
