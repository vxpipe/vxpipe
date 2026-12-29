defmodule Vxpipe.Calls.Dialer.Usage do
  @moduledoc """
  Accounts for incurred dialer work independently of the call archive.
  Rebuild amounts from immutable observations, including failed attempts.
  An interrupted attempt with no measurement is unknown, never a zero charge.
  """
  alias Vxpipe.CallEngine.Usage.{Observation, Settlement}
  alias Vxpipe.Calls.Dialer.Run
  alias Vxpipe.Calls.Repositories

  @callback store_usage_observation(term(), Observation.t()) ::
              {:ok, Observation.t()} | {:error, atom()}
  @callback observations(term(), Run.t()) ::
              {:ok, %{reason: atom() | nil, observations: [Observation.t()]}} | {:error, atom()}

  def record(%Observation{} = observation, options) do
    with {:ok, repo} <- Repositories.fetch(options, :dialer_usage_repository),
         do: Repositories.call(repo, :store_usage_observation, [observation])
  end

  def summary(%Run{} = run, options) do
    with {:ok, repo} <- Repositories.fetch(options, :dialer_usage_repository),
         {:ok, %{reason: reason, observations: observations}} <-
           Repositories.call(repo, :observations, [run]) do
      {:ok, summarize(reason, observations)}
    end
  end

  defp summarize(reason, observations) do
    pending =
      observations
      |> Enum.group_by(& &1.attempt_id)
      |> Enum.count(fn {_, attempt} ->
        not Enum.any?(attempt, &known?(&1.outcome, &1.measurement != nil))
      end)

    partial = pending > 0 or reason in [:abandoned, :owner_lost]

    case Settlement.derive(observations) do
      {:ok, settlement} ->
        estimated = Enum.any?(settlement.amounts, &(&1.status == :estimate))

        %{
          amounts: settlement.amounts,
          incomplete: partial or estimated,
          unknown_attempts: pending
        }

      {:error, :empty_observations} ->
        %{amounts: [], incomplete: partial, unknown_attempts: pending}

      {:error, _} ->
        %{amounts: [], incomplete: true, unknown_attempts: pending}
    end
  end

  @doc false
  def known?(outcome, measured), do: measured and outcome in [:succeeded, :failed, :cancelled]
end
