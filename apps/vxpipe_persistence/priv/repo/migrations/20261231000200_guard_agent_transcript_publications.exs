defmodule Vxpipe.Persistence.Repo.Migrations.GuardAgentTranscriptPublications do
  use Ecto.Migration

  @agent_output ~s|jsonb_path_exists(transcript_sources, '$.outputs.* ? (@ == "agent_stt")')|

  def up do
    alter table(:flow_publications) do
      add(:agent_transcript_writer, :boolean, null: false, default: false)
    end

    create(
      index(:flow_publications, [:flow_id],
        name: :agent_transcript_publications,
        where: @agent_output
      )
    )

    # Callers and agents share the selected policy. Older publishers do not
    # know this field, even when they can read an independent caller binding.
    execute("""
    CREATE FUNCTION #{schema()}guard_agent_transcript_publications() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF jsonb_path_exists(NEW.transcript_sources, '$.outputs.* ? (@ == "agent_stt")')
         OR EXISTS (
           SELECT 1 FROM #{schema()}flow_publications
           WHERE flow_id = NEW.flow_id AND #{@agent_output}
         ) THEN
        RAISE EXCEPTION 'This Flow needs a publisher that supports agent transcripts'
          USING ERRCODE = '23514', CONSTRAINT = 'flow_agent_transcript_downgrade';
      END IF;
      RETURN NEW;
    END
    $$
    """)

    execute("""
    CREATE TRIGGER guard_agent_transcript_publications
    BEFORE INSERT ON #{schema()}flow_publications
    FOR EACH ROW WHEN (NOT NEW.agent_transcript_writer)
    EXECUTE FUNCTION #{schema()}guard_agent_transcript_publications()
    """)
  end

  def down do
    execute("LOCK TABLE #{schema()}flow_publications IN ACCESS EXCLUSIVE MODE")

    execute("""
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM #{schema()}flow_publications WHERE #{@agent_output}) THEN
        RAISE EXCEPTION 'Cannot remove protection for published agent transcripts';
      END IF;
    END
    $$
    """)

    execute("DROP TRIGGER guard_agent_transcript_publications ON #{schema()}flow_publications")
    execute("DROP FUNCTION #{schema()}guard_agent_transcript_publications()")
    drop(index(:flow_publications, [:flow_id], name: :agent_transcript_publications))

    alter table(:flow_publications) do
      remove(:agent_transcript_writer)
    end
  end

  defp schema do
    if prefix(), do: ~s("#{String.replace(prefix(), "\"", "\"\"")}".), else: ""
  end
end
