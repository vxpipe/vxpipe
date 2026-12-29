defmodule Vxpipe.Persistence.Repo.Migrations.BindDraftDataRequests do
  use Ecto.Migration

  def up do
    alter table(:data_requests) do
      add(
        :dialer_run_id,
        references(:flow_dialer_runs, column: :run_id, type: :uuid, on_delete: :delete_all)
      )
    end

    execute("ALTER TABLE data_requests ALTER COLUMN call_id DROP NOT NULL")

    create(
      constraint(:data_requests, :data_request_exactly_one_parent,
        check: "num_nonnulls(call_id, dialer_run_id) = 1"
      )
    )

    create(index(:data_requests, [:dialer_run_id], where: "dialer_run_id IS NOT NULL"))
  end

  def down do
    execute("DELETE FROM data_requests WHERE dialer_run_id IS NOT NULL")
    execute("ALTER TABLE data_requests ALTER COLUMN call_id SET NOT NULL")

    alter table(:data_requests) do
      remove(:dialer_run_id)
    end
  end
end
