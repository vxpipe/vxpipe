defmodule Vxpipe.Persistence.Repo.Migrations.IdentifyEditorCreations do
  use Ecto.Migration

  def change do
    alter table(:flows) do
      add(:editor_creation_key, :binary)
      add(:editor_creation_input, :binary)
    end

    create(
      unique_index(:flows, [:tenant_id, :editor_creation_key],
        name: :one_editor_creation,
        where: "editor_creation_key IS NOT NULL"
      )
    )
  end
end
