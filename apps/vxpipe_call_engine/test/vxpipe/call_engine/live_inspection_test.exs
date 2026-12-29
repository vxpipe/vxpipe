defmodule Vxpipe.CallEngine.LiveInspectionTest do
  use ExUnit.Case, async: false

  alias Vxpipe.CallEngine
  alias Vxpipe.CallEngine.Archive.Fact
  alias Vxpipe.CallEngine.CallVariables.{BaselineSnapshot, UpdateSnapshot}
  alias Vxpipe.CallEngine.Command.UpdateCallVariables
  alias Vxpipe.CallEngine.LiveInspection.{Buffer, Port}

  alias Vxpipe.CallEngine.{
    Flow,
    CallInvocation,
    CallVariables,
    FlowCompiler
  }

  @identity %{
    tenant_id: "tenant-inspection",
    call_id: "call-inspection",
    room_id: "room-inspection",
    incarnation_id: "rinc-inspection"
  }

  test "readiness requires an open local observation handoff and never exposes retained data" do
    buffer =
      start_supervised!(
        {Buffer, identity: @identity, maximum_pending_records: 8, maximum_retained_records: 3}
      )

    assert {:ok, resource, :ready} = Buffer.readiness(buffer)
    assert resource.kind == :live_inspection
    assert {:ok, port} = Buffer.port(buffer)
    assert :ok = Port.offer(port, variable_update())
    assert {:ok, ^resource, :ready} = Buffer.readiness(buffer)
    refute inspect(resource) =~ "private-live-value"

    :ok = Port.close(port)
    assert {:ok, ^resource, :failed} = Buffer.readiness(buffer)
  end

  test "retains a bounded private live projection without blocking its producers" do
    buffer =
      start_supervised!(
        {Buffer, identity: @identity, maximum_pending_records: 8, maximum_retained_records: 3}
      )

    assert {:ok, port} = Buffer.port(buffer)

    assert :ok = Port.offer(port, fact(1, :room_opened))
    assert :ok = Port.offer(port, fact(2, :tool_call_started))
    assert :ok = Port.offer(port, variable_update())
    assert :ok = Port.offer(port, fact(3, :tool_call_completed))

    assert {:ok, snapshot} =
             CallEngine.inspect_live_call(@identity.tenant_id, @identity.call_id)

    assert snapshot.incarnation_id == @identity.incarnation_id
    assert snapshot.latest_fact_sequence == 3
    assert snapshot.latest_variable_revision == 1
    assert snapshot.dropped_records == 1
    assert snapshot.rejected_records == 0
    assert Enum.map(snapshot.records, & &1.id) == ["fact-2", "snapshot-1", "fact-3"]
    refute inspect(snapshot) =~ "private-live-value"
    assert Port.stats(port).pending == 0

    stop_supervised!({Buffer, @identity.incarnation_id})

    assert {:error, :call_not_live} =
             CallEngine.inspect_live_call(@identity.tenant_id, @identity.call_id)
  end

  test "projects planned-room facts and accepted Call Variables without archival storage" do
    plan = resolved_plan()
    receiver = Map.fetch!(plan.participants, plan.entry_receiver)

    assert {:ok, room} = Vxpipe.CallEngine.TestCallStartup.start_call_raw(plan)
    variables = CallVariables.whereis(room.incarnation_id)
    # The baseline is published from handle_continue after child startup returns.
    _ = :sys.get_state(variables)

    assert {:ok, initial} = await_snapshot(plan, &(&1.latest_variable_revision == 0))
    assert initial.incarnation_id == room.incarnation_id
    assert Enum.any?(initial.records, &match?(%Fact{kind: :room_opened}, &1))
    assert Enum.any?(initial.records, &match?(%BaselineSnapshot{global_revision: 0}, &1))

    assert {:ok, command} =
             UpdateCallVariables.new(
               tenant_id: plan.tenant_id,
               actor_id: plan.actor_id,
               room_id: plan.room_id,
               incarnation_id: room.incarnation_id,
               participant_id: receiver.participant_id,
               activation_id: receiver.activation_id,
               source_participant_id:
                 plan.participants |> Map.fetch!(plan.entry_caller) |> Map.fetch!(:participant_id),
               correlation_id: unique_id("turn"),
               source: :model,
               event_id: unique_id("tool"),
               section: "intake",
               expected_revision: 0,
               operation: {:merge, %{"summary" => "private-live-value"}},
               deadline: DateTime.add(DateTime.utc_now(), 5, :second)
             )

    assert {:ok, %{"global_revision" => 1}} = CallVariables.update(variables, command)
    assert {:ok, updated} = await_snapshot(plan, &(&1.latest_variable_revision == 1))

    assert Enum.any?(updated.records, fn
             %UpdateSnapshot{
               command_id: command_id,
               participant_id: participant_id,
               global_revision: 1
             } ->
               command_id == command.id and participant_id == receiver.participant_id

             _record ->
               false
           end)

    refute inspect(updated) =~ "private-live-value"

    assert {:ok, room_monitor} =
             CallEngine.monitor_room(plan.tenant_id, plan.room_id, room.incarnation_id)

    assert {:ok, inspection_port} = Buffer.port(plan.tenant_id, plan.call_id)
    incarnation_supervisor = incarnation_supervisor_for(inspection_port.buffer)
    inspection_monitor = Process.monitor(inspection_port.buffer)
    Process.exit(inspection_port.buffer, :kill)

    assert_receive {:DOWN, ^inspection_monitor, :process, _buffer, :killed}
    _ = :sys.get_state(incarnation_supervisor)

    assert {:error, :call_not_live} =
             CallEngine.inspect_live_call(plan.tenant_id, plan.call_id)

    assert {:ok, next_room_monitor} =
             CallEngine.monitor_room(plan.tenant_id, plan.room_id, room.incarnation_id)

    refute_received {:DOWN, ^room_monitor, :process, _, _}
    Process.demonitor(room_monitor, [:flush])
    Process.demonitor(next_room_monitor, [:flush])
  end

  test "a dialer room fails closed without a single-use private inspection owner" do
    plan = dialer()

    assert {:error, :private_inspection_required} =
             Vxpipe.CallEngine.TestCallStartup.start_call_raw(plan)

    assert {:error, :call_not_live} = CallEngine.inspect_live_call(plan.tenant_id, plan.call_id)
  end

  test "private event and variable records survive teardown but are never publicly registered" do
    plan = dialer()
    buffer = start_supervised!(Buffer.dialer(plan, self(), DateTime.add(DateTime.utc_now(), 60)))

    options = [
      dialer_buffer: buffer,
      dialer_meter: self(),
      recording: [enabled: true],
      archive: [enabled: true]
    ]

    assert {:error, :private_inspection_required} =
             Vxpipe.CallEngine.TestCallStartup.start_call_raw(dialer(), options)

    assert {:ok, room} = Vxpipe.CallEngine.TestCallStartup.start_call_raw(plan, options)
    assert_receive {:dialer_changed, ^buffer}, 1000
    assert {:error, :call_not_live} = CallEngine.inspect_live_call(plan.tenant_id, plan.call_id)
    assert {:error, :unavailable} = Buffer.port(plan.tenant_id, plan.call_id)
    assert {:ok, snapshot} = Buffer.private_snapshot(buffer)
    assert snapshot.incarnation_id == room.incarnation_id
    assert Enum.any?(snapshot.records, &match?(%Fact{kind: :room_opened}, &1))
    assert Enum.any?(snapshot.records, &match?(%BaselineSnapshot{global_revision: 0}, &1))

    refute GenServer.whereis(
             Vxpipe.CallEngine.Diagnostics.RoomSupervisor.address(snapshot, :service)
           )

    assert {:ok, mon} = CallEngine.monitor_room(plan.tenant_id, plan.room_id, room.incarnation_id)
    CallEngine.hangup_call(plan.tenant_id, plan.room_id, room.incarnation_id)
    assert_receive {:DOWN, ^mon, :process, _, _}, 2000
    assert {:ok, final} = Buffer.seal(buffer)
    assert final.latest_fact_sequence >= snapshot.latest_fact_sequence
    assert final.latest_variable_revision == 0
    assert {:ok, ^final} = Buffer.private_snapshot(buffer)

    assert {:error, :private_inspection_required} =
             Vxpipe.CallEngine.TestCallStartup.start_call_raw(plan, options)

    assert {:error, :call_not_live} = CallEngine.inspect_live_call(plan.tenant_id, plan.call_id)
  end

  test "the private meter accepts authorized usage without exposing provider IDs to inspection" do
    alias Vxpipe.CallEngine.Usage.{ProviderContext, TelephonyAttempt}
    plan = dialer()
    deadline = DateTime.add(DateTime.utc_now(), 60)
    buffer = start_supervised!(Buffer.dialer(plan, self(), deadline))

    assert {:ok, room} =
             Vxpipe.CallEngine.TestCallStartup.start_call_raw(plan,
               dialer_buffer: buffer,
               dialer_meter: self()
             )

    {:ok, provider} =
      ProviderContext.new(
        name: "telnyx",
        integration_id: "primary-phone",
        operation_id: "leg-private"
      )

    {:ok, _, evidence} =
      TelephonyAttempt.start(
        %{
          tenant_id: plan.tenant_id,
          call_id: plan.call_id,
          room_id: plan.room_id,
          incarnation_id: room.incarnation_id,
          participant_id: plan.participants[plan.entry_caller].participant_id
        },
        "tleg-unique",
        provider,
        DateTime.utc_now(:millisecond)
      )

    wrong = Enum.map(evidence, &%{&1 | call_id: "other"})
    assert :ok = CallEngine.record_telephony_usage(wrong)
    assert :ok = CallEngine.record_telephony_usage(evidence)
    assert_receive {:dialer_usage, ^deadline, ^evidence}, 1000
    refute_received {:dialer_usage, _, _}
    assert {:ok, snapshot} = Buffer.private_snapshot(buffer)
    refute Enum.any?(snapshot.records, &match?(%Fact{kind: :usage_observed}, &1))
    parent = self()

    task =
      start_supervised!(
        {Task, fn -> send(parent, {:inspection, Buffer.private_snapshot(buffer)}) end}
      )

    assert is_pid(task)
    assert_receive {:inspection, {:error, :call_not_live}}
    CallEngine.hangup_call(plan.tenant_id, plan.room_id, room.incarnation_id)
  end

  test "an owner's death removes the bounded private copy" do
    owner =
      start_supervised!(
        {Task,
         fn ->
           receive do
             :close -> :ok
           end
         end}
      )

    buffer =
      start_supervised!(Buffer.dialer(dialer(), owner, DateTime.add(DateTime.utc_now(), 60)))

    mon = Process.monitor(buffer)
    send(owner, :close)
    assert_receive {:DOWN, ^mon, :process, ^buffer, _}, 1000
  end

  test "a stopped private meter cannot open a new room" do
    plan = dialer()
    meter = start_supervised!({Agent, fn -> :meter end})
    monitor = Process.monitor(meter)
    Agent.stop(meter)
    assert_receive {:DOWN, ^monitor, :process, ^meter, :normal}
    buffer = start_supervised!(Buffer.dialer(plan, self(), DateTime.add(DateTime.utc_now(), 60)))

    assert {:error, :private_meter_required} =
             CallEngine.TestCallStartup.start_call(plan,
               dialer_buffer: buffer,
               dialer_meter: meter
             )
  end

  test "a private room delayed in the supervisor cannot start Entry after meter loss" do
    plan = dialer()
    meter = start_supervised!({Agent, fn -> :meter end})
    buffer = start_supervised!(Buffer.dialer(plan, self(), DateTime.add(DateTime.utc_now(), 60)))
    parent = self()
    supervisor = Process.whereis(CallEngine.RoomSupervisor)
    :sys.suspend(supervisor)

    try do
      request =
        start_supervised!(
          {Task,
           fn ->
             result =
               try do
                 CallEngine.TestCallStartup.start_call_raw(plan,
                   dialer_buffer: buffer,
                   dialer_meter: meter
                 )
               catch
                 :exit, _ -> :crash
               end

             send(parent, {:admission, result})
           end}
        )

      await_queued(supervisor, request, System.monotonic_time(:millisecond) + 2_000)
      Agent.stop(meter)
    after
      :sys.resume(supervisor)
    end

    assert_receive {:admission, result}, 2_000
    assert {:error, %CallEngine.Error{code: :room_start_failed}} = result
    assert {:ok, %{records: []}} = Buffer.private_snapshot(buffer)
  end

  defp await_queued(supervisor, request, deadline) do
    {:messages, messages} = Process.info(supervisor, :messages)

    unless Enum.any?(messages, &match?({:"$gen_call", {^request, _}, _}, &1)) do
      assert System.monotonic_time(:millisecond) < deadline

      receive do
        {:admission, result} -> flunk("unexpected early admission #{inspect(result)}")
      after
        5 -> await_queued(supervisor, request, deadline)
      end
    end
  end

  for loss <- [:owner, :meter, :cutoff] do
    @loss loss
    test "a dialer room tree retires on #{loss} independently of the browser and cleanup worker" do
      owner =
        start_supervised!(
          {Task,
           fn ->
             receive do
               :close -> :ok
             end
           end},
          id: :owner
        )

      meter = start_supervised!({Agent, fn -> :meter end}, id: :meter)
      plan = dialer()
      ttl = if @loss == :cutoff, do: 1_000, else: 60_000
      expires_at = DateTime.add(DateTime.utc_now(), ttl, :millisecond)
      buffer = start_supervised!(Buffer.dialer(plan, owner, expires_at))

      assert {:ok, room} =
               CallEngine.TestCallStartup.start_call(plan,
                 dialer_buffer: buffer,
                 dialer_meter: meter
               )

      assert {:ok, monitor} =
               CallEngine.monitor_room_completion(
                 plan.tenant_id,
                 plan.room_id,
                 room.incarnation_id
               )

      try do
        lose(@loss, owner, meter, buffer)
        assert_receive {:DOWN, ^monitor, :process, _, :shutdown}, 2_500
      after
        if @loss == :cutoff, do: :sys.resume(buffer)
      end
    end
  end

  test "only the bound editor can arm teardown for the exact incarnation" do
    plan = dialer()
    buffer = start_supervised!(Buffer.dialer(plan, self(), DateTime.add(DateTime.utc_now(), 60)))

    assert {:ok, room} =
             CallEngine.TestCallStartup.start_call(plan,
               dialer_buffer: buffer,
               dialer_meter: self()
             )

    assert {:ok, monitor} =
             CallEngine.monitor_room_completion(plan.tenant_id, plan.room_id, room.incarnation_id)

    parent = self()

    start_supervised!(
      {Task,
       fn ->
         send(
           parent,
           {:other, CallEngine.retire_dialer(plan.tenant_id, plan.room_id, room.incarnation_id)}
         )
       end}
    )

    assert_receive {:other, {:error, :room_unavailable}}, 1_000

    assert {:error, :room_unavailable} =
             CallEngine.retire_dialer(plan.tenant_id, plan.room_id, "stale")

    assert :ok = CallEngine.retire_dialer(plan.tenant_id, plan.room_id, room.incarnation_id)
    assert_receive {:DOWN, ^monitor, :process, _, :shutdown}, 3_000
  end

  defp lose(:owner, owner, _, _), do: send(owner, :close)
  defp lose(:meter, _, meter, _), do: Agent.stop(meter)
  defp lose(:cutoff, _, _, buffer), do: :sys.suspend(buffer)

  defp dialer do
    plan = resolved_plan()

    %{
      plan
      | origin: :flow_editor_dialer,
        media_policy: %{plan.media_policy | record_audio: false}
    }
  end

  defp fact(sequence, kind) do
    payload =
      case kind do
        :room_opened -> %{"lifecycle" => "open"}
        :tool_call_started -> %{"arguments" => %{}, "name" => "slow_lookup"}
        :tool_call_completed -> %{"name" => "slow_lookup", "result" => %{"ok" => true}}
      end

    Fact.new!(
      id: "fact-#{sequence}",
      kind: kind,
      sequence: sequence,
      tenant_id: @identity.tenant_id,
      call_id: @identity.call_id,
      room_id: @identity.room_id,
      incarnation_id: @identity.incarnation_id,
      participant_id: "assistant-1",
      activation_id: "activation-1",
      correlation_id: "turn-1",
      tool_call_id: if(kind == :room_opened, do: nil, else: "tool-1"),
      occurred_at: DateTime.add(~U[2026-09-09 15:00:00.000000Z], sequence, :second),
      source_policy: %{"revision" => 0},
      payload: payload
    )
  end

  defp variable_update do
    %UpdateSnapshot{
      id: "snapshot-1",
      command_id: "command-1",
      tenant_id: @identity.tenant_id,
      call_id: @identity.call_id,
      room_id: @identity.room_id,
      incarnation_id: @identity.incarnation_id,
      participant_id: "assistant-1",
      activation_id: "activation-1",
      source_participant_id: "caller-1",
      correlation_id: "turn-1",
      source: :model,
      event_id: "tool-1",
      section: "order",
      section_revision: 1,
      global_revision: 1,
      sections: %{
        "order" => %{revision: 1, value: %{"status" => "private-live-value"}}
      },
      source_policy: %{"revision" => 0},
      occurred_at: ~U[2026-09-09 15:00:02.000000Z]
    }
  end

  defp resolved_plan do
    suffix = System.unique_integer([:positive, :monotonic])
    resource_id = "inspection-flow-#{suffix}"

    flow_input = %{
      schema_version: Flow.schema_version(),
      incoming_call: %{caller: "caller", handled_by: "assistant"},
      defaults: %{
        model_type: "llm",
        capabilities: %{
          speech_to_text: %{provider: "morse_code", model: "morse"},
          llm: %{provider: "fixture", model: "test:scripted"},
          text_to_speech: %{provider: "morse_code", model: "morse"}
        }
      },
      call_variables: %{
        sections: %{
          "order" => %{
            schema: %{
              "type" => "object",
              "properties" => %{"id" => %{"type" => "string"}},
              "additionalProperties" => false
            }
          },
          "intake" => %{
            schema: %{
              "type" => "object",
              "properties" => %{"summary" => %{"type" => "string"}},
              "additionalProperties" => false
            }
          }
        }
      },
      participants: %{
        "caller" => %{
          type: "human",
          connection: %{service: "web", mode: "receive", admission: "start_call"}
        },
        "assistant" => %{
          type: "agent",
          prompt: "Answer briefly.",
          first_message: %{mode: "wait_for_input"},
          variable_permissions: %{
            "order" => ["read"],
            "intake" => ["read", "write"]
          }
        }
      }
    }

    assert {:ok, flow} =
             Flow.new(flow_input, resource_id: resource_id, revision: 1)

    assert {:ok, invocation} =
             CallInvocation.new(
               %{
                 flow: %{id: resource_id, revision: 1},
                 initial_variables: %{"order" => %{"id" => "order-1"}},
                 transport: %{type: "web"}
               },
               tenant_id: "tenant-inspection-room",
               actor_id: "actor-inspection-room",
               call_id: "call-inspection-room-#{suffix}",
               room_id: "room-inspection-room-#{suffix}"
             )

    registries = %{
      host_tools: %{}
    }

    assert {:ok, plan} = FlowCompiler.compile(flow, invocation, registries)
    plan
  end

  defp await_snapshot(plan, predicate, attempts \\ 100)

  defp await_snapshot(plan, predicate, attempts) when attempts > 0 do
    case CallEngine.inspect_live_call(plan.tenant_id, plan.call_id) do
      {:ok, snapshot} = result ->
        if predicate.(snapshot), do: result, else: await_snapshot(plan, predicate, attempts - 1)

      {:error, :call_not_live} ->
        await_snapshot(plan, predicate, attempts - 1)
    end
  end

  defp await_snapshot(_plan, _predicate, 0), do: {:error, :projection_timeout}

  defp unique_id(prefix) do
    "#{prefix}-#{System.unique_integer([:positive, :monotonic])}"
  end

  defp incarnation_supervisor_for(buffer) do
    Vxpipe.CallEngine.RoomSupervisor
    |> DynamicSupervisor.which_children()
    |> Enum.find_value(fn {_id, supervisor, :supervisor, _modules} ->
      if Enum.any?(Supervisor.which_children(supervisor), fn
           {_id, ^buffer, :worker, _modules} -> true
           _child -> false
         end) do
        supervisor
      end
    end)
  end
end
