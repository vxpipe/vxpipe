defmodule Vxpipe.Calls.Dialer.Inspection do
  @moduledoc """
  A bounded, private view of a single room. Preserve only the display fields
  needed by the inspection presenter. The executable plan, media assets and
  remote tool bindings have no place in a retained result.
  """
  alias Vxpipe.CallEngine.ResolvedCallPlan
  alias Vxpipe.CallEngine.ResolvedCallPlan.TranscriptSources
  alias Vxpipe.CallEngine.LiveInspection.Snapshot

  alias Vxpipe.Calls.{
    CallHistory,
    CallSummary,
    LiveCallInspection,
    PreparedCallFactory,
    UsageReport,
    VariableActivity,
    VariableSnapshotHistory
  }

  alias Vxpipe.Calls.Dialer.Run

  @derive {Inspect, only: [:revision, :dropped, :rejected, :incomplete, :usage_incomplete]}
  @enforce_keys [
    :call,
    :prepared_call,
    :history,
    :updates,
    :usage,
    :revision,
    :latest_fact_sequence,
    :dropped,
    :rejected,
    :incomplete,
    :usage_incomplete
  ]
  defstruct @enforce_keys

  @plan ~w(tenant_id call_id room_id flow_id flow_revision schema_version entry_caller entry_receiver
           origin direction media_policy call_variables transcript_policy)a
  @participant ~w(flow_key participant_id name kind description prompt transfers model_type)a
  @failed [:failed, :owner_lost, :unavailable, :abandoned, :media_failed, :connection_timeout]

  def capture(%ResolvedCallPlan{origin: :flow_editor_dialer} = plan) do
    people =
      Map.new(plan.participants, fn {key, participant} ->
        {key, describe(participant)}
      end)

    sections =
      Map.new(plan.call_variables.sections, fn {key, definition} ->
        {key, Map.take(definition, [:name, :schema])}
      end)

    definitions = %{plan.call_variables | sections: sections}

    {:ok,
     %{
       select(plan, @plan)
       | participants: people,
         call_variables: definitions,
         transcript_sources: sources(plan)
     }}
  end

  def capture(_), do: {:error, :not_found}

  defp sources(
         %{
           transcript_policy: :selected,
           entry_caller: key,
           transcript_sources: %TranscriptSources{entry_caller: key, caller: caller}
         } = plan
       )
       when caller in [:human_stt, :sts, :none] do
    outputs =
      for {agent, _} <- plan.participants,
          {_, label} <- [TranscriptSources.for_agent(plan, agent)],
          into: %{},
          do: {agent, label}

    %TranscriptSources{entry_caller: key, caller: caller, outputs: outputs}
  end

  defp sources(_), do: nil

  defp describe(participant) do
    tools = Map.new(participant.tools, fn {name, _} -> {name, true} end)
    connection = select(participant.connection, [:service, :mode, :connection_type, :number])
    capabilities = participant.capabilities

    models =
      Map.new(Map.from_struct(capabilities), fn {kind, selection} ->
        {kind, select(selection, [:kind, :provider, :model])}
      end)

    %{
      select(participant, @participant)
      | connection: connection,
        tools: tools,
        capabilities: struct(capabilities.__struct__, models)
    }
  end

  defp select(nil, _fields), do: nil
  defp select(value, fields), do: struct(value.__struct__, Map.take(value, fields))

  def project(%Run{} = run, plan, snapshot, revision, usage) do
    with true <- bound?(run, plan),
         {:ok, facts, variables} <- records(run, snapshot) do
      {history, updates} = history(facts, variables, plan.call_variables)
      call = summary(run, snapshot)
      {report, partial} = usage_report(usage)

      {:ok,
       %__MODULE__{
         call: call,
         prepared_call: prepared(run, plan, call),
         history: history,
         updates: updates,
         usage: report,
         usage_incomplete: partial,
         revision: revision,
         latest_fact_sequence: snapshot && snapshot.latest_fact_sequence,
         dropped: if(snapshot, do: snapshot.dropped_records, else: 0),
         rejected: if(snapshot, do: snapshot.rejected_records, else: 0),
         incomplete: run.reason in @failed or missing?(snapshot, history)
       }}
    else
      _ -> {:error, :not_found}
    end
  end

  defp bound?(run, plan) do
    plan.origin == :flow_editor_dialer and plan.call_id == run.run_id and
      plan.room_id == run.room_id and
      plan.tenant_id == run.draft.tenant_key and plan.flow_id == run.draft.flow_id and
      plan.flow_revision == run.draft.revision and is_binary(run.incarnation_id) and
      DateTime.before?(DateTime.utc_now(), run.expires_at)
  end

  defp records(_run, nil), do: {:ok, [], []}

  defp records(run, %Snapshot{} = snapshot) do
    if exact_room?(run.room_id, run.incarnation_id, snapshot.room_id, snapshot.incarnation_id),
      do: LiveCallInspection.records(snapshot, run.draft.tenant_key, run.run_id),
      else: {:error, :not_found}
  end

  defp records(_, _), do: {:error, :not_found}

  @doc false
  def exact_room?(expected, binding, room, incarnation),
    do: expected == room and binding == incarnation

  defp history(facts, snapshots, definitions) do
    variables = %VariableSnapshotHistory{snapshots: snapshots, latest: List.last(snapshots)}
    visible = VariableActivity.project(variables, definitions)
    # Preserve the action computed while the original verdict was known.
    # A withheld response verdict and a cleared decision can both be nil.
    {CallHistory.new(Enum.sort_by(facts, & &1.sequence), visible.history), visible.updates}
  end

  defp summary(run, snapshot) do
    %CallSummary{
      id: run.run_id,
      tenant_key: run.draft.tenant_key,
      flow_id: run.draft.flow_id,
      flow_revision: run.draft.revision,
      state: if(run.state == :ended, do: :ended, else: :running),
      created_at: run.created_at,
      started_at: run.created_at,
      ended_at: run.ended_at,
      terminal_reason: run.reason,
      latest_variable_revision: snapshot && snapshot.latest_variable_revision
    }
  end

  defp prepared(run, plan, call) do
    value = PreparedCallFactory.prepared_call(plan, [], %{}, now: run.created_at)

    %{
      value
      | state: call.state,
        incarnation_id: run.incarnation_id,
        started_at: run.created_at,
        ended_at: run.ended_at,
        terminal_reason: run.reason,
        incoming_from: run.draft.caller_number,
        incoming_to: Map.fetch!(plan.participants, plan.entry_caller).connection.number,
        caller_id_number: run.draft.caller_number
    }
  end

  defp missing?(nil, _), do: true

  defp missing?(snapshot, history) do
    status = history.archive_status
    revisions = history.variable_snapshots.snapshots

    snapshot.dropped_records + snapshot.rejected_records > 0 or
      not continuous?(revisions, snapshot.latest_variable_revision) or
      is_nil(status.last_sequence) or status.last_sequence != snapshot.latest_fact_sequence or
      status.missing_sequence_count > 0 or
      status.duplicate_id_count + status.duplicate_sequence_count > 0
  end

  defp continuous?([%{kind: :baseline} | _] = rows, latest) when is_integer(latest) do
    length(rows) == latest + 1 and
      rows |> Enum.with_index() |> Enum.all?(fn {row, index} -> row.global_revision == index end)
  end

  defp continuous?(_, _), do: false

  defp usage_report({:ok, %{amounts: amounts, incomplete: partial}}) do
    case UsageReport.new(amounts) do
      {:ok, report} -> {{:available, report}, partial}
      _ -> usage_report(:missing)
    end
  end

  defp usage_report(_), do: {{:unavailable, :not_loaded}, true}
end
