defmodule Vxpipe.Persistence.Repo.Migrations.ReplaceDialerReviews do
  use Ecto.Migration

  def change do
    alter table(:flow_dialer_runs) do
      add(:review_replaced, :boolean, null: false, default: false)
    end

    create(
      index(:flow_dialer_runs, [:tenant_key, :user_id, :editor_digest],
        name: :prior_editor_dialer_reviews,
        where: "state = 'ended' AND NOT review_replaced AND run_id IS NOT NULL"
      )
    )
  end
end
