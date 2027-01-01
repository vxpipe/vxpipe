defmodule Vxpipe.Persistence.Test.UsageFixture do
  @moduledoc false

  alias Vxpipe.Persistence.Repo
  alias Vxpipe.Persistence.Schema.{Call, Flow, FlowRevision, Tenant}

  def tenant(key) do
    %Tenant{}
    |> Tenant.changeset(%{key: key, name: "Usage projection tenant"})
    |> Repo.insert!()
  end

  def call(tenant, call_id, room_id, incarnation_id, now) do
    flow =
      %Flow{}
      |> Flow.changeset(%{tenant_id: tenant.id})
      |> Repo.insert!()

    revision =
      %FlowRevision{}
      |> FlowRevision.changeset(%{
        flow_id: flow.id,
        revision: 1,
        schema_version: "20260912.01",
        source: %{},
        source_digest: String.duplicate("a", 64),
        compiled_metadata: %{},
        validation_errors: []
      })
      |> Repo.insert!()

    %Call{}
    |> Call.changeset(%{
      public_id: call_id,
      tenant_id: tenant.id,
      flow_revision_id: revision.id,
      participant_routes: %{},
      entry_caller: "caller",
      entry_receiver: "assistant",
      initial_variables: %{},
      resolved_plan: :erlang.term_to_binary(%{}),
      plan_digest: :crypto.hash(:sha256, "usage-plan"),
      state: :running,
      room_id: room_id,
      incarnation_id: incarnation_id,
      created_at: now,
      started_at: now
    })
    |> Repo.insert!()
  end
end
