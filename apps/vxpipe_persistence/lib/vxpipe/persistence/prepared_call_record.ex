defmodule Vxpipe.Persistence.PreparedCallRecord do
  @moduledoc false

  alias Vxpipe.Calls.PreparedCall
  alias Vxpipe.Persistence.ResolvedPlanCodec
  alias Vxpipe.Persistence.Schema.Call

  @spec changeset(PreparedCall.t(), struct(), struct()) :: Ecto.Changeset.t()
  def changeset(call, tenant, revision) do
    Call.changeset(%Call{}, %{
      public_id: call.id,
      tenant_id: tenant.id,
      flow_revision_id: revision.id,
      flow_publication_version: call.flow_publication_version,
      participant_routes: call.participant_routes,
      entry_caller: call.entry_caller,
      entry_receiver: call.entry_receiver,
      initial_variables: call.initial_variables,
      resolved_plan: ResolvedPlanCodec.encode(call.plan),
      plan_digest: call.plan_digest,
      outgoing_outcome: call.outgoing_outcome,
      dial_submitted_at: call.dial_submitted_at,
      answered_at: call.answered_at,
      dial_ended_at: call.dial_ended_at,
      idempotency_key: call.idempotency_key,
      idempotency_digest: call.idempotency_digest,
      to_number: call.to_number,
      from_number: call.from_number,
      incoming_from: call.incoming_from,
      incoming_to: call.incoming_to,
      caller_id_number: call.caller_id_number,
      caller_id_name: call.caller_id_name,
      caller_sip_uri: call.caller_sip_uri,
      state: call.state,
      room_id: call.room_id,
      created_at: call.created_at,
      started_at: call.started_at,
      ended_at: call.ended_at,
      hangup_requested_at: call.hangup_requested_at,
      incarnation_id: call.incarnation_id,
      terminal_reason: call.terminal_reason
    })
    |> Ecto.Changeset.validate_required([:flow_publication_version])
    |> validate_replay(call.plan)
  end

  defp validate_replay(changeset, %{transcript_policy: nil, transcript_sources: nil}),
    do: changeset

  # Claims load the inserted plan after commit. Reject an unreadable pin while
  # the call and its initial legs can still roll back together.
  defp validate_replay(changeset, plan) do
    Ecto.Changeset.validate_change(changeset, :resolved_plan, fn field, bytes ->
      case ResolvedPlanCodec.decode(bytes) do
        {:ok, ^plan} -> []
        _ -> [{field, "cannot restore the selected transcript sources"}]
      end
    end)
  end

  @spec load(Call.t(), {struct(), struct(), struct()}) ::
          {:ok, PreparedCall.t()} | {:error, term()}
  def load(call, {tenant, flow, revision}) do
    with {:ok, plan} <- ResolvedPlanCodec.decode(call.resolved_plan),
         :ok <- stored_version(call.flow_publication_version, plan) do
      {:ok,
       %PreparedCall{
         id: call.public_id,
         tenant_key: tenant.key,
         flow_id: Integer.to_string(flow.id),
         flow_revision: revision.revision,
         flow_publication_version: call.flow_publication_version,
         schema_version: revision.schema_version,
         participant_routes: call.participant_routes,
         entry_caller: call.entry_caller,
         entry_receiver: call.entry_receiver,
         initial_variables: call.initial_variables,
         plan: plan,
         plan_digest: call.plan_digest,
         outgoing_outcome: call.outgoing_outcome,
         dial_submitted_at: call.dial_submitted_at,
         answered_at: call.answered_at,
         dial_ended_at: call.dial_ended_at,
         idempotency_key: call.idempotency_key,
         idempotency_digest: call.idempotency_digest,
         to_number: call.to_number,
         from_number: call.from_number,
         incoming_from: call.incoming_from,
         incoming_to: call.incoming_to,
         caller_id_number: call.caller_id_number,
         caller_id_name: call.caller_id_name,
         caller_sip_uri: call.caller_sip_uri,
         state: call.state,
         room_id: call.room_id,
         created_at: call.created_at,
         started_at: call.started_at,
         ended_at: call.ended_at,
         hangup_requested_at: call.hangup_requested_at,
         incarnation_binding_verified: call.incarnation_binding_verified,
         gateway_cleanup_required: call.gateway_cleanup_required,
         gateway_cleanup_completed_at: call.gateway_cleanup_completed_at,
         incarnation_id: call.incarnation_id,
         terminal_reason: call.terminal_reason
       }}
    end
  end

  defp stored_version(nil, %{transcript_policy: nil, transcript_sources: nil}), do: :ok
  defp stored_version(version, _) when is_integer(version) and version > 0, do: :ok
  defp stored_version(_, _), do: {:error, :invalid_stored_call_plan}
end
