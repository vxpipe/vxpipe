defmodule Vxpipe.Persistence.Repo.Migrations.IndexUsageAmountsByAttempt do
  use Ecto.Migration

  def change do
    create(index(:usage_amounts, [:call_id, :attempt_id]))
  end
end
