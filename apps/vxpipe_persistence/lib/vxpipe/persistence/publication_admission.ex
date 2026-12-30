defmodule Vxpipe.Persistence.PublicationAdmission do
  @moduledoc "Check the selected publication inside the new call transaction."

  import Ecto.Query

  alias Vxpipe.Calls.PublishedFlow
  alias Vxpipe.Persistence.FlowId
  alias Vxpipe.Persistence.Schema.{Flow, FlowPublication, FlowRevision}

  def select_revision(repo, call) do
    query =
      from(revision in FlowRevision,
        join: flow in assoc(revision, :flow),
        join: tenant in assoc(flow, :tenant),
        where:
          tenant.key == ^call.tenant_key and
            flow.id == ^FlowId.database_id(call.flow_id) and
            revision.revision == ^call.flow_revision,
        select: {tenant, flow, revision}
      )

    case repo.one(query) do
      nil -> {:error, :flow_revision_not_found}
      selection -> {:ok, selection}
    end
  end

  # Credential checks take their locks first. A concurrent publish can finish
  # while we wait for the Flow, so read its event after taking the shared lock.
  def confirm(repo, {tenant, flow, revision}, call) do
    pointer =
      repo.one(
        from(live in Flow,
          where: live.id == ^flow.id and live.tenant_id == ^tenant.id,
          lock: "FOR SHARE",
          select: {live.published_revision_id, live.published_version}
        )
      )

    with {id, version} <- pointer,
         true <- PublishedFlow.current?(revision.id, call.flow_publication_version, id, version),
         %FlowPublication{} = event <-
           repo.get_by(FlowPublication, flow_id: flow.id, version: version, flow_revision_id: id),
         :ok <- PublishedFlow.verify_call(event, call) do
      {:ok, :current}
    else
      {:error, _} = error -> error
      nil -> {:error, :invalid_publication}
      false -> {:error, :flow_publication_changed}
    end
  end
end
