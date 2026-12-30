defmodule Vxpipe.Persistence.CallPublicationMigrationTest do
  use Vxpipe.Persistence.DataCase, async: false

  @migration Path.expand(
               "../../../priv/repo/migrations/20261230000200_bind_calls_to_flow_publications.exs",
               __DIR__
             )

  Code.require_file(@migration)
  alias Vxpipe.Persistence.Repo.Migrations.BindCallsToFlowPublications

  setup do
    Repo.query!("""
    CREATE TEMP TABLE flow_publications (
      flow_id bigint, flow_revision_id bigint, version integer, PRIMARY KEY (flow_id, version)
    ) ON COMMIT DROP
    """)

    Repo.query!("CREATE TEMP TABLE calls (id bigint, flow_revision_id bigint) ON COMMIT DROP")
    Repo.query!("INSERT INTO flow_publications VALUES (1, 21, 6), (1, 22, 7)")
    Repo.query!("INSERT INTO calls VALUES (10, 21)")
    migrate(:up)
    :ok
  end

  test "unversioned historical calls survive a schema round trip" do
    assert %{rows: [[10, 21, nil]]} = Repo.query!("SELECT * FROM pg_temp.calls")
    migrate(:down)
    assert %{rows: [[10, 21]]} = Repo.query!("SELECT * FROM pg_temp.calls")
    migrate(:up)
    assert %{rows: [[10, 21, nil]]} = Repo.query!("SELECT * FROM pg_temp.calls")
  end

  test "a version must belong to the same revision and cannot be silently discarded" do
    assert {:error, %Postgrex.Error{postgres: %{code: :foreign_key_violation}}} =
             Repo.query("INSERT INTO pg_temp.calls VALUES (11,21,7)", [], mode: :savepoint)

    Repo.query!("INSERT INTO pg_temp.calls VALUES (11,22,7)")

    assert_raise Postgrex.Error, ~r/publication versions/, fn ->
      Repo.transaction(fn -> migrate(:down) end, mode: :savepoint)
    end

    assert {:error, %Postgrex.Error{postgres: %{code: :foreign_key_violation}}} =
             Repo.query("INSERT INTO pg_temp.calls VALUES (12,21,7)", [], mode: :savepoint)

    assert %{rows: [[11, 22, 7]]} = Repo.query!("SELECT * FROM pg_temp.calls WHERE id=11")
  end

  defp migrate(direction) do
    Ecto.Migration.Runner.run(
      Repo,
      Repo.config(),
      20_261_230_000_200,
      BindCallsToFlowPublications,
      :forward,
      direction,
      direction,
      prefix: "pg_temp",
      log: false
    )
  end
end
