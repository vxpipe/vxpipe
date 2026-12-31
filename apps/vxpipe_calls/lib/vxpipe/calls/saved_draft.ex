defmodule Vxpipe.Calls.SavedDraft do
  @moduledoc """
  Recheck the latest saved revision after preparing a Dialer call or an
  isolated preview. A private draft is independent of the live publication.
  """

  alias Vxpipe.CallEngine.ResolvedCallPlan.TranscriptSources
  alias Vxpipe.Calls.{FlowPublication, Repositories}

  def verify(saved, plan, options) do
    with {:ok, repository} <- Repositories.fetch(options, :flow_repository),
         {:ok, head} <- latest(repository, saved) do
      cond do
        not same_revision?(saved, head) -> {:error, :stale_revision}
        head.validation_errors != [] -> {:error, :invalid_draft}
        not current_bindings?(plan, head) -> {:error, :stale_bindings}
        true -> :ok
      end
    end
  end

  defp same_revision?(saved, head) do
    saved.tenant_key == head.tenant_key and saved.flow_id == head.flow_id and
      saved.revision == head.revision and saved.source_digest == head.source_digest
  end

  defp current_bindings?(plan, head) do
    matches?(
      FlowPublication.current(),
      plan.transcript_policy,
      head.tenant_timezone,
      plan.tenant_timezone
    ) and
      TranscriptSources.valid?(plan)
  end

  @doc false
  def matches?(policy, pin, zone, compiled_zone),
    do: policy == pin and zone == compiled_zone

  defp latest({module, _} = repository, saved) do
    scope = [saved.tenant_key, saved.flow_id]

    if function_exported?(module, :latest_draft, 3) do
      Repositories.call(repository, :latest_draft, scope)
    else
      # Adapters without a projection must check the head after the revision read.
      with {:ok, stored} <-
             Repositories.call(repository, :fetch_revision, scope ++ [saved.revision]),
           {:ok, next} <- Repositories.call(repository, :next_revision, scope) do
        if stored.revision + 1 == next, do: {:ok, stored}, else: {:error, :stale_revision}
      end
    end
  end
end
