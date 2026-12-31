defmodule Vxpipe.Persistence.UsageSampleMigrationTest do
  use Vxpipe.Persistence.DataCase, async: false

  @migration Path.expand(
               "../../../priv/repo/migrations/20261231000100_add_usage_sample_unit.exs",
               __DIR__
             )
  Code.require_file(@migration)

  alias Vxpipe.Persistence.Repo.Migrations.AddUsageSampleUnit

  setup do
    Repo.query!("CREATE TEMP TABLE call_facts (kind text, payload jsonb) ON COMMIT DROP")
    Repo.query!("CREATE TEMP TABLE usage_observations (measurement jsonb) ON COMMIT DROP")

    Repo.query!("""
    CREATE TEMP TABLE usage_amounts (
      unit text CONSTRAINT usage_amounts_unit CHECK (unit IN ('tokens', 'characters', 'milliseconds', 'requests', 'currency'))
    ) ON COMMIT DROP
    """)

    Repo.query!("INSERT INTO usage_amounts VALUES ('milliseconds')")
    migrate(:up)
    :ok
  end

  test "old measurements survive a downgrade and unknown units remain invalid" do
    assert {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} =
             Repo.query("INSERT INTO usage_amounts VALUES ('frames')", [], mode: :savepoint)

    migrate(:down)
    assert %{rows: [["milliseconds"]]} = Repo.query!("SELECT * FROM pg_temp.usage_amounts")

    assert {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} =
             Repo.query("INSERT INTO usage_amounts VALUES ('samples')", [], mode: :savepoint)
  end

  for {table, values, field} <- [
        {"call_facts", ~s('usage_observed', '{"measurement":{"unit":"samples"}}'),
         "payload #>> '{measurement,unit}'"},
        {"usage_observations", ~s('{"unit":"samples"}'), "measurement->>'unit'"},
        {"usage_amounts", "'samples'", "unit"}
      ] do
    test "do not downgrade past sample data in #{table}" do
      Repo.query!("INSERT INTO pg_temp.#{unquote(table)} VALUES (#{unquote(values)})")

      assert_raise Postgrex.Error, ~r/samples|usage_amounts_unit/, fn ->
        Repo.transaction(fn -> migrate(:down) end, mode: :savepoint)
      end

      assert %{rows: [[true]]} =
               Repo.query!(
                 "SELECT EXISTS (SELECT FROM pg_temp.#{unquote(table)} WHERE #{unquote(field)} = 'samples')"
               )
    end
  end

  defp migrate(direction) do
    Ecto.Migration.Runner.run(
      Repo,
      Repo.config(),
      20_261_231_000_100,
      AddUsageSampleUnit,
      :forward,
      direction,
      direction,
      prefix: "pg_temp",
      log: false
    )
  end
end
