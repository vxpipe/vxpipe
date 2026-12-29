defmodule Vxpipe.Persistence.Repo.Migrations.ConfirmDialerMedia do
  use Ecto.Migration

  def change do
    alter table(:flow_dialer_runs) do
      add(:media_confirmed, :boolean, null: false, default: false)
    end
  end
end
