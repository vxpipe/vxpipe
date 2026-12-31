defmodule Vxpipe.Persistence.Repo.Migrations.AddUsageSampleUnit do
  use Ecto.Migration

  @existing "'tokens', 'characters', 'milliseconds', 'requests', 'currency'"

  def up, do: replace_units(@existing <> ", 'samples'")

  def down do
    # The immutable facts can precede projection into observations and amounts.
    # Check all three representations in this transaction before downgrading.
    check = "kind <> 'usage_observed' OR payload #>> '{measurement,unit}' <> 'samples'"
    create(constraint(:call_facts, :call_facts_no_samples, check: check))

    create(
      constraint(:usage_observations, :observations_no_samples,
        check: "measurement->>'unit' <> 'samples'"
      )
    )

    replace_units(@existing)

    drop(constraint(:usage_observations, :observations_no_samples))
    drop(constraint(:call_facts, :call_facts_no_samples))
  end

  defp replace_units(units) do
    drop(constraint(:usage_amounts, :usage_amounts_unit))
    create(constraint(:usage_amounts, :usage_amounts_unit, check: "unit IN (#{units})"))
  end
end
