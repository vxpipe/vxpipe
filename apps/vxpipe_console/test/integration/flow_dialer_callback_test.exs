defmodule Vxpipe.Console.Integration.FlowDialerCallbackTest do
  use ExUnit.Case, async: false
  import Vxpipe.Console.Test.FlowDialer
  alias Vxpipe.AgentRuntime.{ModelResponse, ToolCall}
  alias Vxpipe.Calls
  alias Vxpipe.Calls.Dialer.{Scope, Sweeper}
  alias Vxpipe.Console.Test.{FlowDialerClock, FlowDialerPhone}
  alias Vxpipe.Console.TestDataRequestFlow, as: CRM
  alias Vxpipe.Examples.DataRequestReceiver
  alias Vxpipe.Gateway.Dialer
  alias Vxpipe.Persistence.{DataDestinationStore, DataRequestStore, IdentitySessionStore, Repo}
  alias Vxpipe.Persistence.Dialer.Store
  alias Vxpipe.Persistence.Schema.{DataRequest, DialerRun}

  @moduletag integration: true, capture_log: true

  setup do
    CRM.configure_flow() |> with_editor()
  end

  for variant <- [:unpublished, :published, :modified] do
    @variant variant
    test "a signed #{@variant} editor request can update only its original active room", ctx do
      ctx = draft(ctx, @variant)
      {run, worker, headers, raw} = deliver(ctx, "/crm")
      %{"request_id" => id, "flow" => flow, "variables" => variables} = JSON.decode!(raw)

      assert flow == %{
               "flow_id" => ctx.scope.flow_id,
               "name" => "Private intake",
               "draft" => true,
               "draft_id" => ctx.scope.revision
             }

      assert Enum.sort(Map.keys(variables)) == ["crm_info", "customer"]
      verify(ctx, headers, raw, id)
      assert CRM.callback_with_token(ctx, id, ctx.foreign).status == 401

      assert CRM.callback(ctx, id, Map.put(CRM.values(), "internal", %{"private" => "never"})).status ==
               403

      assert %{status: 202, body: receipt} = CRM.callback(ctx, id)
      assert receipt["global_revision"] == 1
      assert %{status: 202, body: ^receipt} = CRM.callback(ctx, id)

      assert CRM.callback(ctx, id, put_in(CRM.values(), ["customer", "name"], "Changed")).status ==
               409

      assert {:ok, %{origin: :flow_editor_dialer, target: target, receipt: saved}} =
               DataRequestStore.fetch(Repo, CRM.token_digest(ctx, id), id)

      assert target.call_id == run.run_id
      assert target.incarnation_id == run.incarnation_id
      assert saved.global_revision == 1
      assert {:error, :not_found} = Calls.fetch_call(ctx.tenant, run.run_id, ctx.options)
      send(worker, :acknowledge)
      stop(ctx, run)
      assert CRM.callback(ctx, id).status == 404
    end
  end

  test "a signed request cannot outlive the private run, even while the sweeper is offline", c do
    opts = Keyword.put(c.options, :dialer_repository, {FlowDialerClock, {Repo, 6}})
    ctx = draft(%{c | options: opts}, :unpublished)
    {run, worker, headers, raw} = deliver(ctx, "/crm")
    %{"request_id" => id, "expires_at" => timestamp} = JSON.decode!(raw)
    verify(ctx, headers, raw, id)
    send(worker, :acknowledge)
    {:ok, cutoff, _} = DateTime.from_iso8601(timestamp)
    request = Repo.get!(DataRequest, id)
    assert request.dialer_run_id == run.run_id
    assert cutoff == run.expires_at
    assert request.expires_at == cutoff
    assert {:ok, %{receipt: nil}} = DataRequestStore.fetch(Repo, CRM.token_digest(ctx, id), id)

    [{owner, _}] = Registry.lookup(Dialer.Registry, run.run_id)
    ref = Process.monitor(owner)
    assert_receive {:DOWN, ^ref, :process, ^owner, _}, 8_000

    wait_until(
      fn -> DateTime.before?(DateTime.utc_now(), cutoff) end,
      fn
        true -> nil
        false -> :expired
      end,
      System.monotonic_time(:millisecond) + 1_000
    )

    assert Repo.get(DialerRun, run.id)
    assert Repo.get(DataRequest, id)
    assert CRM.callback(ctx, id).status == 404
    assert {:error, :not_found} = Dialer.start(ctx.scope, run.id, ctx.options)
    sweeper = start_supervised!({Sweeper, [repository: {Store, Repo}]})
    _ = :sys.get_state(sweeper)
    refute Repo.get(DialerRun, run.id)
    refute Repo.get(DataRequest, id)
    assert CRM.callback(ctx, id).status == 404
    assert {:error, :not_found} = Dialer.start(ctx.scope, run.id, ctx.options)
    refute_received {:delivery, _, _, _, _}
  end

  test "a late reply after an Intake transfer cannot write into Billing", c do
    ctx = draft(c, :with_billing)
    {run, worker, _headers, raw} = deliver(ctx, "/crm")
    id = JSON.decode!(raw)["request_id"]
    send(worker, :acknowledge)
    {:ok, %{activation_id: activation}} = Dialer.status(ctx.scope, run.id, ctx.options)
    key = press(run, activation, 1, "6")
    assert {:ok, %{status: :pending}} = Dialer.press(ctx.scope, run.id, key, ctx.options)
    assert %{status: :applied} = settled(ctx, run.id, key)
    {:ok, %{inspection: before}} = Dialer.observe(ctx.scope, run.id, nil, ctx.options)
    assert %{status: 200, body: receipt} = CRM.callback(ctx, id)
    assert %{"failure_reason" => "participant_unavailable", "failed_at" => stamp} = receipt
    assert is_binary(stamp)
    assert %{status: 200, body: ^receipt} = CRM.callback(ctx, id)
    {:ok, %{inspection: after_callback}} = Dialer.observe(ctx.scope, run.id, nil, ctx.options)
    assert before.call.latest_variable_revision == after_callback.call.latest_variable_revision
    assert before.history.variable_snapshots == after_callback.history.variable_snapshots
    stop(ctx, run)
    assert CRM.callback(ctx, id).status == 404
  end

  test "a webhook cannot supply an initially missing protected routing number", context do
    {ctx, run, key} = transfer(context, "customer", "desk_number")

    assert %{status: :failed, reason: "destination_connection_unavailable"} =
             settled(ctx, run.id, key)

    stop(ctx, run)
    refute_received {:test_telephony_dial, _}
  end

  test "a configured callback to the caller uses its pinned number and the receiving line",
       context do
    {ctx, run, _key} = transfer(context, "caller", "phone_number")
    {dial, _leg} = FlowDialerPhone.ringing()
    assert dial.to == "+1234567890"
    assert dial.from == "+15550001000"
    stop(ctx, run)
    assert_receive {:test_telephony_end_leg, end_leg}, 2_000
    assert end_leg.leg.leg_id == dial.leg_id
    refute_received {:test_telephony_dial, _}
  end

  test "redelivery, redial and editing preserve the admitted request and destination", context do
    ctx = draft(context, :unpublished)
    {first, worker, _, raw} = deliver(ctx, "/crm")
    original = JSON.decode!(raw)
    assert original["flow"]["draft_id"] == 1
    send(worker, :acknowledge)
    stop(ctx, first)

    {second, delivery, headers, next_raw} = deliver(ctx, "/crm")
    second_body = JSON.decode!(next_raw)
    id = second_body["request_id"]
    assert original["flow"] == second_body["flow"]
    refute id == original["request_id"]
    refute first.run_id == second.run_id
    verify(ctx, headers, next_raw, id)

    url = "https://example.com/billing"
    {:ok, issued} = DataDestinationStore.create(ctx.store, ctx.tenant, url)

    changed =
      put_in(
        ctx.source,
        ["participants", "intake", "tools", "data_request", "settings", "url"],
        url
      )

    {:ok, saved} =
      Calls.save_flow(ctx.tenant, changed, Keyword.put(ctx.options, :flow_id, ctx.scope.flow_id))

    assert saved.revision == 2

    send(delivery, {:deliver, CRM.unavailable_api()})
    assert_receive {:ack, 503}, 3_000
    assert_receive {:delivery, ^delivery, "/crm", retried, retry_body}, 5_000
    assert :crypto.hash(:sha256, retry_body) == :crypto.hash(:sha256, next_raw)
    verify(ctx, retried, next_raw, id)
    assert CRM.callback(ctx, id).status == 202
    send(delivery, :acknowledge)
    stop(ctx, second)

    updated = %{ctx | scope: %{ctx.scope | revision: 2}, issued: issued}
    {third, final, headers, body} = deliver(updated, "/billing")
    assert %{"flow" => %{"draft_id" => 2}, "request_id" => another} = JSON.decode!(body)
    refute another == id
    verify(updated, headers, body, another)
    assert CRM.callback_with_token(ctx, another, CRM.response_token(ctx, id)).status == 404
    assert CRM.callback(ctx, another).status == 202
    send(final, :acknowledge)
    stop(updated, third)
  end

  test "callbacks cannot outlive the editor's authority even before the next owner check",
       context do
    ctx =
      draft(
        %{context | options: Keyword.put(context.options, :dialer_check_ms, 30_000)},
        :published
      )

    {run, worker, _, raw} = deliver(ctx, "/crm")
    request = JSON.decode!(raw)["request_id"]
    :ok = IdentitySessionStore.revoke_one(ctx.digest, DateTime.utc_now())
    assert CRM.callback(ctx, request).status == 410
    send(worker, :acknowledge)
    assert {:error, :forbidden} = Dialer.status(ctx.scope, run.id, ctx.options)
  end

  for stage <- [:writer_lookup, :writer_commit, :receipt_replay] do
    @stage stage
    test "ending edit access during #{stage} prevents stale application and acknowledgement",
         context do
      options =
        Keyword.merge(context.options, variable_writer: __MODULE__, dialer_check_ms: 30_000)

      ctx = draft(%{context | options: options}, :unpublished)
      {_run, worker, _, raw} = deliver(ctx, "/crm")
      request = JSON.decode!(raw)["request_id"]
      if @stage == :receipt_replay, do: assert(CRM.callback(ctx, request).status == 202)
      observer = self()

      task =
        Task.async(fn ->
          Process.put(:checkpoint, {observer, @stage})

          Calls.respond_to_data_request(
            CRM.response_token(ctx, request),
            request,
            %{"variables" => CRM.values()},
            ctx.options
          )
        end)

      assert_receive {:blocked, writer}, 2_000
      :ok = IdentitySessionStore.revoke_one(ctx.digest, DateTime.utc_now())
      send(writer, :release)
      assert Task.await(task) == {:error, :expired}
      if @stage == :writer_lookup, do: refute_received(:patch_started)
      if @stage == :writer_commit, do: assert_received({:patch_result, {:error, :expired}})
      send(worker, :acknowledge)
    end
  end

  def data_request_target(pin, id) do
    result = Vxpipe.CallEngine.data_request_target(pin, id)
    barrier([:writer_lookup, :receipt_replay])
    result
  end

  def patch_variables(auth, id, fields) do
    checkpoint = Process.get(:checkpoint)
    if checkpoint, do: send(elem(checkpoint, 0), :patch_started)
    barrier([:writer_commit])
    result = Vxpipe.CallEngine.patch_variables(auth, id, fields)
    if checkpoint, do: send(elem(checkpoint, 0), {:patch_result, result})
    result
  end

  defp barrier(stages) do
    with {observer, stage} <- Process.get(:checkpoint),
         true <- stage in stages do
      send(observer, {:blocked, self()})

      receive do
        :release -> :ok
      after
        3_000 -> flunk("writer barrier expired")
      end
    end
  end

  defp stop(ctx, run) do
    assert {:ok, _} = Dialer.stop(ctx.scope, run.id, :hangup, ctx.options)
    await(ctx, run.id, :ended)
  end

  defp deliver(ctx, path) do
    %{run: run} = ready(ctx)
    {client, channel, offer} = make_offer()
    {:ok, answer} = Dialer.offer(ctx.scope, run.id, offer, ctx.options)
    connect(client, channel, answer)
    await(ctx, run.id, :connected)
    assert_receive {:test_agent_runtime_stream, model, _}, 5_000
    {:ok, tool} = ToolCall.new(id: "lookup", name: "data_request", arguments: %{})
    {:ok, response} = ModelResponse.new(text: "", tool_calls: [tool])
    send(model, {:test_agent_runtime_response, {:ok, response}})
    assert_receive {:delivery, worker, ^path, headers, raw}, 5_000
    assert_receive {:test_agent_runtime_stream, _, _}, 5_000
    {run, worker, headers, raw}
  end

  defp transfer(context, section, variable) do
    input = dynamic_phone(section, variable)
    ctx = context |> FlowDialerPhone.configure() |> saved(input)
    {run, worker, headers, raw} = deliver(ctx, "/crm")
    body = JSON.decode!(raw)
    id = body["request_id"]
    assert body["caller"]["phone_number"] == "+1234567890"
    verify(ctx, headers, raw, id)
    send(worker, :acknowledge)

    values = put_in(CRM.values(), ["customer", "desk_number"], "+15550001099")
    assert %{status: 202, body: %{"global_revision" => 1}} = CRM.callback(ctx, id, values)
    {:ok, view} = Dialer.observe(ctx.scope, run.id, nil, ctx.options)
    panel = Vxpipe.Console.FlowDialerJSON.render(view).snapshot

    assert get_in(panel, ~w(variables value sections customer value desk_number)) ==
             "+15550001099"

    refute_received {:test_telephony_dial, _}
    {:ok, %{activation_id: activation}} = Dialer.status(ctx.scope, run.id, ctx.options)
    key = press(run, activation, 1, "6")
    assert {:ok, %{status: :pending}} = Dialer.press(ctx.scope, run.id, key, ctx.options)
    {ctx, run, key}
  end

  defp dynamic_phone(section, variable) do
    phone = %{
      "type" => "human",
      "description" => "Staff desk",
      "connection" => %{
        "service" => "saved-phone",
        "mode" => "dial",
        "number_from_variable" => %{"section" => section, "variable" => variable},
        "caller_id" => %{"type" => "incoming_number"}
      }
    }

    CRM.source()
    |> Map.put("name", "Customer desk")
    |> put_in(
      ["call_variables", "sections", "customer", "schema", "properties", "desk_number"],
      %{"type" => "string"}
    )
    |> put_in(
      ["call_variables", "sections", "caller"],
      CRM.section(%{"phone_number" => "string"})
    )
    |> put_in(["participants", "caller", "connection"], %{
      "service" => "saved-phone",
      "mode" => "receive",
      "admission" => "start_call",
      "number" => "+15550001000"
    })
    |> put_in(["participants", "desk"], phone)
    |> put_in(["participants", "intake", "first_message"], %{"mode" => "generated"})
    |> put_in(["participants", "intake", "transfers"], ["desk"])
    |> put_in(["participants", "intake", "keypad_actions"], %{
      "caller" => %{"6" => %{"type" => "transfer", "participant" => "desk"}}
    })
  end

  defp draft(ctx, variant) do
    input =
      CRM.source()
      |> Map.put("name", "Private intake")
      |> put_in(["participants", "intake", "first_message"], %{"mode" => "generated"})

    input =
      if variant == :with_billing do
        billing = %{
          "type" => "agent",
          "description" => "Billing",
          "prompt" => "Help with invoices.",
          "first_message" => %{"mode" => "wait_for_input"},
          "tools" => %{},
          "transfers" => []
        }

        input
        |> put_in(["participants", "billing"], billing)
        |> put_in(["participants", "intake", "transfers"], ["billing"])
        |> put_in(["participants", "intake", "keypad_actions"], %{
          "caller" => %{"6" => %{"type" => "transfer", "participant" => "billing"}}
        })
      else
        input
      end

    {:ok, first} = Calls.save_flow(ctx.tenant, input, ctx.options)

    if variant in [:modified, :published] do
      assert {:ok, _} = Calls.publish_flow(ctx.tenant, first.flow_id, first.revision, ctx.options)
    end

    saved =
      if variant == :modified do
        updated = put_in(input, ["participants", "intake", "prompt"], "Help again.")

        {:ok, next} =
          Calls.save_flow(ctx.tenant, updated, Keyword.put(ctx.options, :flow_id, first.flow_id))

        next
      else
        first
      end

    {:ok, scope} = Scope.new(ctx.principal, ctx.tenant, saved.flow_id, saved.revision, ctx.tab)
    Map.merge(ctx, %{scope: scope, source: input})
  end

  defp verify(ctx, headers, raw, id) do
    config =
      DataRequestReceiver.init(
        tenant: ctx.tenant,
        endpoint_id: ctx.issued.id,
        public_keys: ctx.issued.public_keys,
        origin: ctx.api,
        seen: self()
      )

    assert match?(
             {:ok, ^id, _, _},
             DataRequestReceiver.verify(config, headers, raw, DateTime.utc_now())
           )
  end
end
