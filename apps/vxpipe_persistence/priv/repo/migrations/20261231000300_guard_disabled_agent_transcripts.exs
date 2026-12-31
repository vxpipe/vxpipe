defmodule Vxpipe.Persistence.Repo.Migrations.GuardDisabledAgentTranscripts do
  use Ecto.Migration

  @disabled ~s|jsonb_path_exists(transcript_sources, '$.outputs.* ? (@ == "none")')|

  def up do
    create(
      index(:flow_publications, [:flow_id], name: :disabled_agent_transcripts, where: @disabled)
    )

    execute("""
    CREATE FUNCTION #{schema()}guard_disabled_agent_transcripts() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF jsonb_path_exists(NEW.transcript_sources, '$.outputs.* ? (@ == "none")')
         OR EXISTS (
           SELECT 1 FROM #{schema()}flow_publications
           WHERE flow_id = NEW.flow_id AND #{@disabled}
         ) THEN
        RAISE EXCEPTION 'This Flow needs a publisher that supports disabled agent transcripts'
          USING ERRCODE = '23514', CONSTRAINT = 'flow_agent_transcript_downgrade';
      END IF;
      RETURN NEW;
    END
    $$
    """)

    execute("""
    CREATE TRIGGER guard_disabled_agent_transcripts
    BEFORE INSERT ON #{schema()}flow_publications
    FOR EACH ROW WHEN (NOT NEW.agent_transcript_writer)
    EXECUTE FUNCTION #{schema()}guard_disabled_agent_transcripts()
    """)
  end

  def down do
    execute("LOCK TABLE #{schema()}flow_publications IN ACCESS EXCLUSIVE MODE")

    execute("""
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM #{schema()}flow_publications WHERE #{@disabled}) THEN
        RAISE EXCEPTION 'Cannot remove protection for disabled agent transcripts';
      END IF;
    END
    $$
    """)

    execute("DROP TRIGGER guard_disabled_agent_transcripts ON #{schema()}flow_publications")
    execute("DROP FUNCTION #{schema()}guard_disabled_agent_transcripts()")
    drop(index(:flow_publications, [:flow_id], name: :disabled_agent_transcripts))
  end

  defp schema do
    if prefix(), do: ~s("#{String.replace(prefix(), "\"", "\"\"")}".), else: ""
  end
end
