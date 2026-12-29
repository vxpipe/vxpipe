defmodule Vxpipe.Persistence.Repo.Migrations.CreateFlowDialerObservations do
  use Ecto.Migration

  def change do
    create table(:flow_dialer_observations) do
      add(
        :call_id,
        references(:flow_dialer_runs, column: :run_id, type: :uuid, on_delete: :delete_all),
        null: false
      )

      add(:public_id, :text, null: false)
      add(:attempt_id, :text, null: false)
      add(:capability, :text, null: false)
      add(:delivery_id, :text)
      add(:source_sequence, :bigint)
      add(:provider, :map, null: false)
      add(:attribution, :map, null: false)
      add(:measurement, :map)
      add(:outcome, :text, null: false)
      add(:observed_at, :utc_datetime_usec, null: false)
    end

    create(unique_index(:flow_dialer_observations, [:call_id, :public_id]))
  end
end
