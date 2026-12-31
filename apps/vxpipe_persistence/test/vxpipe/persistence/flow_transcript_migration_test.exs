defmodule Vxpipe.Persistence.FlowTranscriptMigrationTest do
  use Vxpipe.Persistence.DataCase, async: false

  @migration Path.expand(
               "../../../priv/repo/migrations/20261230000100_pin_flow_transcript_sources.exs",
               __DIR__
             )

  @agent_guard Path.expand(
                 "../../../priv/repo/migrations/20261231000200_guard_agent_transcript_publications.exs",
                 __DIR__
               )

  Code.require_file(
    "../../../priv/repo/migrations/20261231000300_guard_disabled_agent_transcripts.exs",
    __DIR__
  )

  Code.require_file(@agent_guard)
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
                 [policy, sources],
                 mode: :savepoint
               )
    end

    assert {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} =
             Repo.query(
               "INSERT INTO flow_publications VALUES (1,21,7,'selected','null'::jsonb)",
               [],
               mode: :savepoint
             )

    Repo.query!("INSERT INTO flow_publications VALUES (1,21,7,'selected','{}'::jsonb)")

    Repo.query!(
      "INSERT INTO flow_publications (flow_id, flow_revision_id, version) VALUES (2,22,1)"
    )

    assert {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} =
             Repo.query(
               "INSERT INTO flow_publications (flow_id, flow_revision_id, version) VALUES (1,22,8)",
               [],
               mode: :savepoint
             )

    assert_raise Postgrex.Error, ~r/selected transcript/, fn ->
      Repo.transaction(fn -> migrate(:down) end, mode: :savepoint)
    end

    assert %{rows: [["selected"]]} =
             Repo.query!(
               "SELECT transcript_policy FROM pg_temp.flow_publications WHERE flow_id=1 AND version=7"
             )
  end

  @native %{"outputs" => %{"first" => "sts", "second" => "sts"}}
  @agent %{"outputs" => %{"first" => "sts", "second" => "agent_stt"}}

  test "a caller-only writer cannot silently change a published decision to omit agent text" do
    guard_agents(:up)
    guard_disabled(:up)
    disabled = %{"outputs" => %{"assistant" => "none"}}
    assert {:ok, _} = new_insert(1, 7, disabled)

    assert {:error, %Postgrex.Error{postgres: %{constraint: "flow_agent_transcript_downgrade"}}} =
             old_insert(1, 8, @native)

    assert {:error, %Postgrex.Error{postgres: %{constraint: "flow_agent_transcript_downgrade"}}} =
             old_insert(2, 1, disabled)

    assert_raise Postgrex.Error, fn ->
      Repo.transaction(fn -> guard_disabled(:down) end, mode: :savepoint)
    end
  end

  test "a database without disabled agent transcripts can roll back" do
    guard_agents(:up)
    guard_disabled(:up)
    assert {:ok, _} = new_insert(1, 7, @native)
    guard_disabled(:down)
  end

  defp guard_disabled(direction) do
    Ecto.Migration.Runner.run(
      Repo,
      Repo.config(),
      20_261_231_000_300,
      Vxpipe.Persistence.Repo.Migrations.GuardDisabledAgentTranscripts,
      :forward,
      direction,
      direction,
      prefix: "pg_temp",
      log: false
    )
  end

  test "a caller-only writer cannot drop an agent binding, even on an identical revision" do
    assert {:ok, _} = old_insert(1, 7, @agent)
    guard_agents(:up)
    assert {:ok, _} = old_insert(2, 1, @native)

    assert {:error, %Postgrex.Error{postgres: %{constraint: "flow_agent_transcript_downgrade"}}} =
             old_insert(1, 8, @native)

    assert {:error, %Postgrex.Error{postgres: %{constraint: "flow_agent_transcript_downgrade"}}} =
             old_insert(2, 2, @agent)

    assert {:ok, _} = new_insert(1, 8, @native)

    assert {:error, %Postgrex.Error{postgres: %{constraint: "flow_agent_transcript_downgrade"}}} =
             old_insert(1, 9, @native)

    assert_raise Postgrex.Error, ~r/published agent transcripts/, fn ->
      Repo.transaction(fn -> guard_agents(:down) end, mode: :savepoint)
    end

    assert {:error, %Postgrex.Error{postgres: %{constraint: "flow_agent_transcript_downgrade"}}} =
             old_insert(1, 9, @native)

    assert {:ok, _} = new_insert(1, 9, @agent)

    assert %{rows: [[7, @agent], [8, @native], [9, @agent]]} =
             Repo.query!(
               "SELECT version, transcript_sources FROM pg_temp.flow_publications WHERE flow_id=1 AND version>6 ORDER BY version"
             )
  end

  test "an agent publication made after upgrade blocks both previous publisher formats" do
    guard_agents(:up)
    assert {:ok, _} = new_insert(1, 7, @agent)

    assert {:error, %Postgrex.Error{postgres: %{constraint: "flow_agent_transcript_downgrade"}}} =
             old_insert(1, 8, @native)

    assert_raise Postgrex.Error, ~r/published agent transcripts/, fn ->
      Repo.transaction(fn -> guard_agents(:down) end, mode: :savepoint)
    end

    assert {:error, %Postgrex.Error{postgres: %{constraint: "flow_agent_transcript_downgrade"}}} =
             Repo.query(
               "INSERT INTO flow_publications (flow_id, flow_revision_id, version) VALUES (1,22,8)",
               [],
               mode: :savepoint
             )
  end

  test "rolling back before an agent publication preserves selected caller events" do
    guard_agents(:up)
    assert {:ok, _} = new_insert(1, 7, @native)
    guard_agents(:down)
    assert {:ok, _} = old_insert(1, 8, @native)

    assert %{rows: [[7, @native], [8, @native]]} =
             Repo.query!(
               "SELECT version, transcript_sources FROM pg_temp.flow_publications WHERE flow_id=1 AND version>6 ORDER BY version"
             )
  end

  defp old_insert(id, version, sources) do
    Repo.query(
      """
      INSERT INTO flow_publications (flow_id, flow_revision_id, version, transcript_policy, transcript_sources)
      VALUES ($1, 21, $2, 'selected', $3)
      """,
      [id, version, sources],
      mode: :savepoint
    )
  end

  defp new_insert(id, version, sources) do
    Repo.query(
      """
      INSERT INTO flow_publications (flow_id, flow_revision_id, version, transcript_policy, transcript_sources, agent_transcript_writer)
      VALUES ($1, 21, $2, 'selected', $3, true)
      """,
      [id, version, sources],
      mode: :savepoint
    )
  end

  defp guard_agents(direction) do
    Ecto.Migration.Runner.run(
      Repo,
      Repo.config(),
      20_261_231_000_200,
      Vxpipe.Persistence.Repo.Migrations.GuardAgentTranscriptPublications,
      :forward,
      direction,
      direction,
      prefix: "pg_temp",
      log: false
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
      direction,
      prefix: "pg_temp",
      log: false
    )
  end
end
