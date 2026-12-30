defmodule Vxpipe.Calls.Dialer.InspectionTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.{Flow, CallInvocation, FlowCompiler}
  alias Vxpipe.CallEngine.Archive.Fact
  alias Vxpipe.CallEngine.CallVariables.BaselineSnapshot
  alias Vxpipe.CallEngine.LiveInspection.Snapshot
  alias Vxpipe.Calls.Dialer.{Inspection, Run}
  alias Vxpipe.Calls.UsageReport

  setup do
    {:ok, flow} =
      Flow.new(
        %{
          schema_version: Flow.schema_version(),
          incoming_call: %{caller: "visitor", handled_by: "agent"},
          defaults: %{
            model_type: "llm",
            capabilities: %{
              speech_to_text: %{provider: "morse_code", model: "morse"},
              text_to_speech: %{provider: "morse_code", model: "morse"}
            }
          },
          participants: %{
            "visitor" => %{
              type: "human",
              connection: %{service: "web", mode: "receive", admission: "start_call"}
            },
            "agent" => %{
              type: "agent",
              prompt: "Help",
              capabilities: %{llm: %{provider: "fixture", model: "test"}}
            }
          }
        },
        resource_id: "20",
        revision: 3
      )

    {:ok, invocation} =
      CallInvocation.new(%{flow: %{id: "20", revision: 3}, transport: %{type: "web"}},
        tenant_id: "desk",
        actor_id: "user",
        call_id: "preview",
        room_id: "room"
      )

    {:ok, plan} = FlowCompiler.compile(flow, invocation, %{host_tools: %{}})

    now = DateTime.utc_now()

    run = %Run{
      id: "attempt",
      run_id: "preview",
      room_id: "room",
      incarnation_id: "exact",
      draft: %{tenant_key: "desk", flow_id: "20", revision: 3, caller_number: nil},
      state: :active,
      created_at: now,
      prepared_until: DateTime.add(now, 60),
      expires_at: DateTime.add(now, 3600)
    }

    fact =
      Fact.new!(
        id: "speech",
        sequence: 1,
        tenant_id: "desk",
        call_id: "preview",
        room_id: "room",
        incarnation_id: "exact",
        kind: :participant_transcription_final,
        occurred_at: now,
        source_policy: %{"save_transcripts" => true},
        participant_id: "visitor",
        payload: %{"text" => "yes", "final" => true, "Authorization" => "omit me"}
      )

    variables = %BaselineSnapshot{
      id: "baseline",
      tenant_id: "desk",
      call_id: "preview",
      room_id: "room",
      incarnation_id: "exact",
      global_revision: 0,
      occurred_at: now,
      source_policy: %{},
      sections: %{"unavailable" => %{revision: 0, value: %{"secret" => "omit me"}}}
    }

    snapshot = %Snapshot{
      tenant_id: "desk",
      call_id: "preview",
      room_id: "room",
      incarnation_id: "exact",
      records: [fact, variables],
      latest_fact_sequence: 1,
      latest_variable_revision: 0,
      dropped_records: 0,
      rejected_records: 0
    }

    %{run: run, plan: %{plan | origin: :flow_editor_dialer}, snapshot: snapshot, fact: fact}
  end

  test "projects independent event and variable clocks with the same filtering as inspection",
       ctx do
    assert {:ok, view} = read(ctx)
    assert view.call.state == :running
    assert view.call.latest_variable_revision == 0
    assert view.revision == 5
    assert view.latest_fact_sequence == 1
    assert view.prepared_call.entry_caller == "visitor"
    assert view.prepared_call.incarnation_id == "exact"
    assert {:available, %UsageReport{amounts: []}} = view.usage
    refute view.incomplete
    assert [fact] = view.history.transcript
    assert fact.payload == %{"text" => "yes", "final" => true}
    refute String.contains?(:erlang.term_to_binary(view), "omit me")

    denied = %{ctx.fact | source_policy: %{"save_transcripts" => false}}
    assert {:ok, redacted} = read(%{ctx | snapshot: %{ctx.snapshot | records: [denied]}})
    refute String.contains?(:erlang.term_to_binary(redacted.history), "yes")
    assert redacted.incomplete
  end

  test "retains the configured line and SIP connection type without carrying registration data",
       ctx do
    caller = Map.fetch!(ctx.plan.participants, "visitor")

    connection = %{
      caller.connection
      | service: "office",
        connection_type: "sip",
        sip_credential_id: "private-binding",
        number: "+15550001200"
    }

    plan = %{
      ctx.plan
      | participants:
          Map.put(ctx.plan.participants, "visitor", %{caller | connection: connection})
    }

    run = %{ctx.run | draft: %{ctx.run.draft | caller_number: "+1234567890"}}
    assert {:ok, view} = read(%{ctx | plan: plan, run: run})
    assert view.prepared_call.incoming_to == "+15550001200"
    assert view.prepared_call.caller_id_number == "+1234567890"

    assert Map.fetch!(view.prepared_call.plan.participants, "visitor").connection.connection_type ==
             "sip"

    refute String.contains?(:erlang.term_to_binary(view), "private-binding")
  end

  test "a partially visible response cannot be mistaken for an engine decision reset", ctx do
    sections = %{
      "profile" => %{
        schema: %{"properties" => %{"tier" => %{}}},
        value: "private-runtime-input",
        validator: nil
      }
    }

    plan = ctx.plan
    plan = put_in(plan.call_variables.sections, sections)

    snapshot = %{
      ctx.snapshot
      | records: ctx.snapshot.records ++ [response(1)],
        latest_variable_revision: 1
    }

    assert {:ok, view} = read(%{ctx | plan: plan, snapshot: snapshot})
    assert view.history.variable_snapshots.latest.success == nil
    assert %{updates: [%{action: :response, payload: payload}]} = view
    refute Map.has_key?(payload, "decision_cleared")
    refute Map.has_key?(payload, "success")
    refute String.contains?(:erlang.term_to_binary(view), "private-runtime-input")
    refute String.contains?(:erlang.term_to_binary(view), "omitted-tier")
  end

  test "absent streams and repeated revisions leave incomplete evidence", ctx do
    [fact, baseline] = ctx.snapshot.records

    for {records, sequence, revision} <- [
          {[], nil, nil},
          {[fact], 1, nil},
          {[baseline], nil, 0},
          {[fact, baseline, response(2), response(2)], 1, 2}
        ] do
      snapshot = %{
        ctx.snapshot
        | records: records,
          latest_fact_sequence: sequence,
          latest_variable_revision: revision
      }

      assert {:ok, view} = read(%{ctx | snapshot: snapshot})
      assert view.incomplete
    end
  end

  defp response(n) do
    %Vxpipe.CallEngine.CallVariables.UpdateSnapshot{
      id: "response",
      command_id: "command",
      tenant_id: "desk",
      call_id: "preview",
      room_id: "room",
      incarnation_id: "exact",
      participant_id: nil,
      activation_id: nil,
      source_participant_id: nil,
      correlation_id: "turn",
      source: :data_request,
      event_id: "received",
      request_id: "84c6848e-dab5-4807-92e2-d38fb3b41cdb",
      success: true,
      global_revision: n,
      section: nil,
      section_revision: nil,
      source_policy: %{},
      occurred_at: DateTime.utc_now(),
      sections: %{
        "crm" => %{revision: 1, value: %{"found" => true, "tier" => "omitted-tier"}},
        "profile" => %{revision: 1, value: %{"tier" => "visible"}}
      },
      changed_paths_by_section: %{"crm" => [["found"]], "profile" => [["tier"]]}
    }
  end

  test "rejects a foreign plan, record or snapshot even for the same tenant", ctx do
    for field <- [:room_id, :call_id, :tenant_id] do
      assert {:error, :not_found} = read(%{ctx | plan: Map.put(ctx.plan, field, "other")})
    end

    for field <- [:room_id, :call_id, :tenant_id, :incarnation_id] do
      assert {:error, :not_found} = read(%{ctx | snapshot: Map.put(ctx.snapshot, field, "other")})
      record = Map.put(ctx.fact, field, "other")
      assert {:error, :not_found} = read(%{ctx | snapshot: %{ctx.snapshot | records: [record]}})
    end

    assert {:error, :not_found} = read(%{ctx | plan: %{ctx.plan | flow_revision: 2}})
    assert {:error, :not_found} = read(%{ctx | plan: %{ctx.plan | origin: nil}})
    assert {:error, :not_found} = read(%{ctx | run: %{ctx.run | expires_at: DateTime.utc_now()}})
  end

  test "a sealed result names its real outcome and accounts for missing records or usage", ctx do
    ended = %{ctx.run | state: :ended, reason: :hangup, ended_at: DateTime.utc_now()}
    assert {:ok, final} = read(%{ctx | run: ended})
    assert final.call.state == :ended
    assert final.call.terminal_reason == :hangup
    refute final.incomplete
    loss = %{ctx.snapshot | dropped_records: 2, rejected_records: 3}
    assert {:ok, partial} = read(%{ctx | run: ended, snapshot: loss})
    assert partial.incomplete
    assert {partial.dropped, partial.rejected} == {2, 3}
    assert {:ok, missing} = read(%{ctx | run: ended, snapshot: nil}, {:error, :unavailable})
    assert missing.incomplete and missing.history.facts == []
    assert missing.usage == {:unavailable, :not_loaded}
    assert {:ok, pending} = read(ctx, {:ok, %{amounts: [], incomplete: true}})
    assert pending.usage_incomplete
    assert {:ok, aborted} = read(%{ctx | run: %{ended | reason: :failed}})
    assert aborted.incomplete
  end

  defp read(ctx, usage \\ {:ok, %{amounts: [], incomplete: false}}) do
    with {:ok, metadata} <- Inspection.capture(ctx.plan) do
      Inspection.project(ctx.run, metadata, ctx.snapshot, 5, usage)
    end
  end
end
