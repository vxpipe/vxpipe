defmodule Vxpipe.Persistence.FlowDirectoryStore do
  @moduledoc "One tenant-scoped query for a page of Flows, live status and call counts."

  import Ecto.Query

  alias Vxpipe.Calls.FlowSummary
  alias Vxpipe.Calls.Tenant, as: DomainTenant
  alias Vxpipe.Persistence.Schema.{Call, Flow, FlowPublication, FlowRevision, Tenant}
  require Vxpipe.Persistence.FlowPublications, as: FlowPublications

  def list(repo, tenant_key, limit, offset, writer) do
    selected? = writer == :selected

    latest_numbers =
      from(revision in FlowRevision,
        group_by: revision.flow_id,
        select: %{
          flow_id: revision.flow_id,
          revision: max(revision.revision)
        }
      )

    call_counts =
      from(call in Call,
        join: revision in FlowRevision,
        on: revision.id == call.flow_revision_id,
        group_by: revision.flow_id,
        select: %{flow_id: revision.flow_id, value: count(call.id)}
      )

    flow_page =
      from(flow in Flow,
        join: tenant in Tenant,
        on: tenant.id == flow.tenant_id,
        join: latest_number in subquery(latest_numbers),
        on: latest_number.flow_id == flow.id,
        join: latest in FlowRevision,
        on:
          latest.flow_id == flow.id and
            latest.revision == latest_number.revision,
        left_join: published in FlowRevision,
        on: published.id == flow.published_revision_id,
        left_join: current in FlowPublication,
        on:
          current.flow_id == flow.id and current.version == flow.published_version and
            current.flow_revision_id == published.id and published.flow_id == flow.id,
        left_join: calls in subquery(call_counts),
        on: calls.flow_id == flow.id,
        where: tenant.key == ^tenant_key,
        order_by: [desc: latest.inserted_at, desc: flow.id],
        limit: ^limit,
        offset: ^offset,
        select: %{
          tenant_id: flow.tenant_id,
          id: type(flow.id, :string),
          name: fragment("?->>'name'", latest.source),
          latest_revision: latest.revision,
          published_revision: published.revision,
          published_version: flow.published_version,
          unpublished_changes:
            FlowPublications.comparison(
              latest.source,
              published.source,
              current,
              ^selected?
            ),
          call_count: coalesce(calls.value, 0),
          updated_at: latest.inserted_at
        }
      )

    totals =
      from(flow in Flow,
        group_by: flow.tenant_id,
        select: %{tenant_id: flow.tenant_id, value: count(flow.id)}
      )

    query =
      from(tenant in Tenant,
        left_join: total in subquery(totals),
        on: total.tenant_id == tenant.id,
        left_join: flow in subquery(flow_page),
        on: flow.tenant_id == tenant.id,
        where: tenant.key == ^tenant_key,
        order_by: [desc: flow.updated_at, desc: flow.id],
        select: {
          tenant.key,
          tenant.name,
          tenant.timezone,
          tenant.inserted_at,
          flow.id,
          flow.name,
          flow.latest_revision,
          flow.published_revision,
          flow.published_version,
          flow.unpublished_changes,
          flow.call_count,
          flow.updated_at,
          coalesce(total.value, 0)
        }
      )

    query
    |> repo.all()
    |> flow_page(writer)
  end

  defp flow_page([], _writer), do: {:error, :tenant_not_found}

  defp flow_page(
         [
           {key, tenant_name, tenant_zone, tenant_inserted_at, nil, nil, nil, nil, nil, nil, nil,
            nil, total}
         ],
         _writer
       ) do
    tenant = %DomainTenant{
      key: key,
      name: tenant_name,
      timezone: tenant_zone,
      inserted_at: tenant_inserted_at
    }

    {:ok, {tenant, [], total}}
  end

  defp flow_page(rows, writer) do
    [{key, tenant_name, tenant_zone, tenant_inserted_at, _, _, _, _, _, _, _, _, total} | _rest] =
      rows

    tenant = %DomainTenant{
      key: key,
      name: tenant_name,
      timezone: tenant_zone,
      inserted_at: tenant_inserted_at
    }

    flows =
      Enum.map(rows, fn {_key, _tenant_name, _tenant_zone, _tenant_inserted_at, id, name,
                         latest_revision, published_revision, published_version,
                         unpublished_changes, call_count, updated_at, ^total} ->
        %FlowSummary{
          id: id,
          name: name,
          latest_revision: latest_revision,
          published_revision: published_revision,
          published_version: published_version,
          unpublished_changes: FlowPublications.changed?(unpublished_changes, writer),
          call_count: call_count,
          updated_at: updated_at
        }
      end)

    {:ok, {tenant, flows, total}}
  end
end
