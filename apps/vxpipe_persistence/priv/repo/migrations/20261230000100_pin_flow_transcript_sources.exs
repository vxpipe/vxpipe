defmodule Vxpipe.Persistence.Repo.Migrations.PinFlowTranscriptSources do
  use Ecto.Migration

  def up do
    alter table(:flow_publications) do
      add(:transcript_policy, :text)
      add(:transcript_sources, :map)
    end

    create(
      constraint(:flow_publications, :flow_transcript_policy_pair,
        check: """
        (transcript_policy IS NULL AND transcript_sources IS NULL)
        OR (transcript_policy IS NOT NULL AND transcript_policy = 'selected'
            AND transcript_sources IS NOT NULL AND jsonb_typeof(transcript_sources) = 'object')
        """
      )
    )

    create(
      index(:flow_publications, [:flow_id],
        name: :selected_flow_publications,
        where: "transcript_policy = 'selected'"
      )
    )

    # A previous binary also updates the Flow under the tenant publication lock,
    # but does not know the new columns. Roll its entire publish transaction back.
    execute("""
    CREATE FUNCTION #{schema()}guard_flow_transcript_policy() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF EXISTS (
        SELECT 1 FROM #{schema()}flow_publications
        WHERE flow_id = NEW.flow_id AND transcript_policy = 'selected'
      ) THEN
        RAISE EXCEPTION 'Cannot downgrade a selected transcript policy'
          USING ERRCODE = '23514', CONSTRAINT = 'flow_transcript_policy_downgrade';
      END IF;
      RETURN NEW;
    END
    $$
    """)

    execute("""
    CREATE TRIGGER guard_flow_transcript_policy
    BEFORE INSERT ON #{schema()}flow_publications
    FOR EACH ROW WHEN (NEW.transcript_policy IS NULL)
    EXECUTE FUNCTION #{schema()}guard_flow_transcript_policy()
    """)
  end

  def down do
    execute("LOCK TABLE #{schema()}flow_publications IN ACCESS EXCLUSIVE MODE")

    execute("""
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM #{schema()}flow_publications WHERE transcript_policy IS NOT NULL) THEN
        RAISE EXCEPTION 'Cannot discard selected transcript policies';
      END IF;
    END
    $$
    """)

    execute("DROP TRIGGER guard_flow_transcript_policy ON #{schema()}flow_publications")
    execute("DROP FUNCTION #{schema()}guard_flow_transcript_policy()")
    drop(index(:flow_publications, [:flow_id], name: :selected_flow_publications))
    drop(constraint(:flow_publications, :flow_transcript_policy_pair))

    alter table(:flow_publications) do
      remove(:transcript_sources)
      remove(:transcript_policy)
    end
  end

  defp schema do
    if prefix(), do: ~s("#{String.replace(prefix(), "\"", "\"\"")}".), else: ""
  end
end
