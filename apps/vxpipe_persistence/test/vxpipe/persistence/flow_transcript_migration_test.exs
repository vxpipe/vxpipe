defmodule Vxpipe.Persistence.FlowTranscriptMigrationTest do
  use Vxpipe.Persistence.DataCase, async: false

  @migration Path.expand(
               "../../../priv/repo/migrations/20261230000100_pin_flow_transcript_sources.exs",
               __DIR__
             )

  Code.require_file(@migration)
  alias Vxpipe.Persistence.Repo.Migrations.PinFlowTranscriptSources

  setup do
    Repo.query!("""
    CREATE TEMP TABLE flow_publications (
      flow_id bigint, flow_revision_id bigint, version integer, PRIMARY KEY (flow_id, version)
    ) ON COMMIT DROP
    """)

    Repo.query!("INSERT INTO flow_publications VALUES (1, 21, 6)")
    migrate(:up)
    :ok
  end

  test "an old event keeps its identity and legacy policy across an upgrade and rollback" do
    assert %{rows: [[1, 21, 6, nil, nil]]} =
             Repo.query!("SELECT * FROM pg_temp.flow_publications")

    migrate(:down)
    assert %{rows: [[1, 21, 6]]} = Repo.query!("SELECT * FROM pg_temp.flow_publications")
  end

  test "partial fields, silent downgrade by an old writer and destructive rollback are rejected" do
    for {policy, sources} <- [{nil, %{}}, {"selected", nil}, {"selected", []}, {"future", %{}}] do
      assert {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} =
               Repo.query(
                 "INSERT INTO flow_publications VALUES (1,21,7,$1,$2)",
                 [policy, sources], mode: :savepoint)
    end

    assert {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} =
             Repo.query(
               "INSERT INTO flow_publications VALUES (1,21,7,'selected','null'::jsonb)",
               [], mode: :savepoint)

    Repo.query!("INSERT INTO flow_publications VALUES (1,21,7,'selected','{}'::jsonb)")

    Repo.query!(
      "INSERT INTO flow_publications (flow_id, flow_revision_id, version) VALUES (2,22,1)"
    )

    assert {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} =
             Repo.query(
               "INSERT INTO flow_publications (flow_id, flow_revision_id, version) VALUES (1,22,8)",
               [], mode: :savepoint)

    assert_raise Postgrex.Error, ~r/selected transcript/, fn ->
      Repo.transaction(fn -> migrate(:down) end, mode: :savepoint)
    end

    assert %{rows: [["selected"]]} =
             Repo.query!(
               "SELECT transcript_policy FROM pg_temp.flow_publications WHERE flow_id=1 AND version=7"
             )
  end

  defp migrate(direction) do
    Ecto.Migration.Runner.run(
      Repo,
      Repo.config(),
      20_261_230_000_100,
      PinFlowTranscriptSources,
      :forward,
      direction,
      direction, prefix: "pg_temp", log: false)
  end
end
