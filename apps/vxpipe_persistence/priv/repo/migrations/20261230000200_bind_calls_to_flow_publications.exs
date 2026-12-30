defmodule Vxpipe.Persistence.Repo.Migrations.BindCallsToFlowPublications do
  use Ecto.Migration

  def up do
    create(unique_index(:flow_publications, [:flow_revision_id, :version]))

    # Pre-upgrade calls already carry their own immutable plan. There is no
    # reliable way to recover which publication of that revision they used.
    alter table(:calls) do
      add(
        :flow_publication_version,
        references(:flow_publications,
          column: :version,
          type: :integer,
          with: [flow_revision_id: :flow_revision_id],
          name: :calls_flow_publication_fkey
        )
      )
    end
  end

  def down do
    schema = if prefix(), do: ~s("#{String.replace(prefix(), "\"", "\"\"")}".), else: ""
    execute("LOCK TABLE #{schema}calls IN ACCESS EXCLUSIVE MODE")

    execute("""
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM #{schema}calls WHERE flow_publication_version IS NOT NULL) THEN
        RAISE EXCEPTION 'Cannot discard call publication versions';
      END IF;
    END
    $$
    """)

    alter table(:calls) do
      remove(:flow_publication_version)
    end

    drop(unique_index(:flow_publications, [:flow_revision_id, :version]))
  end
end
