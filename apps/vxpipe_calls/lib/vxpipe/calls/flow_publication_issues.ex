defmodule Vxpipe.Calls.FlowPublicationIssues do
  @moduledoc "Recheck the draft against the installed models and current caller ID inventory."

  alias Vxpipe.CallEngine.{Error, Flow}
  alias Vxpipe.Calls.FlowCallerIds

  def model_errors(flow), do: Enum.map(Flow.model_issues(flow), &Error.to_public/1)

  def refresh(flow, stored, caller_ids) do
    retained =
      Enum.reject(stored, &(Flow.stored_model_issue?(&1) or FlowCallerIds.stored_issue?(&1)))

    combine(model_errors(flow), retained, Enum.map(caller_ids, &Error.to_public/1))
  end

  @doc false
  def combine(models, retained, caller_ids), do: models ++ retained ++ caller_ids
end
