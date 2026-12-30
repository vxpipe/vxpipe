defmodule Vxpipe.Persistence.FlowRevisionRecord do
  @moduledoc "Project a saved revision and its routes with the publication selected for this read."

  alias Vxpipe.Calls.{FlowRevision, ParticipantRoute, TelephonyRoute}
  alias Vxpipe.Persistence.FlowPublications

  def load(
        repo,
        flow,
        revision,
        routes,
        telephony_routes,
        tenant_key,
        timezone,
        writer \\ Vxpipe.Calls.FlowPublication.current()
      ) do
    published? = flow.published_revision_id == revision.id
    version = if published?, do: flow.published_version

    %FlowRevision{
      tenant_key: tenant_key,
      tenant_timezone: timezone || "UTC",
      flow_id: Integer.to_string(flow.id),
      revision: revision.revision,
      schema_version: revision.schema_version,
      source: Vxpipe.Calls.FlowModelFields.project(revision.source),
      source_digest: revision.source_digest,
      compiled_metadata: revision.compiled_metadata,
      validation_errors: Vxpipe.Calls.FlowModelFields.errors(revision.validation_errors),
      validation_warnings: revision.validation_warnings || [],
      routes:
        routes
        |> Enum.map(
          &route(&1, tenant_key, Integer.to_string(flow.id), revision.revision, version)
        )
        |> Enum.sort_by(& &1.participant_ref),
      telephony_routes:
        telephony_routes
        |> Enum.map(
          &telephony_route(
            &1,
            tenant_key,
            Integer.to_string(flow.id),
            revision.revision,
            version
          )
        )
        |> Enum.sort_by(& &1.participant_ref),
      published_at: if(published?, do: flow.published_at),
      publication: FlowPublications.read(repo, flow.id, writer),
      inserted_at: revision.inserted_at
    }
  end

  def route(route, tenant_key, flow_id, flow_revision, version) do
    %ParticipantRoute{
      key: route.public_id,
      tenant_key: tenant_key,
      flow_id: flow_id,
      flow_revision: flow_revision,
      flow_publication_version: version,
      participant_ref: route.participant_ref,
      published_at: route.published_at
    }
  end

  def telephony_route(route, tenant_key, flow_id, flow_revision, version) do
    %TelephonyRoute{
      tenant_key: tenant_key,
      flow_id: flow_id,
      flow_revision: flow_revision,
      flow_publication_version: version,
      participant_ref: route.participant_ref,
      service: route.service,
      number: route.number,
      published_at: route.published_at
    }
  end
end
