defmodule Vxpipe.Console.Integration.FlowDialerIdentityTest do
  use ExUnit.Case, async: false
  import Vxpipe.Console.Test.FlowDialer

  alias Vxpipe.Calls.{Flows, ProviderCredentials, SIPAccounts, TelephonyServices}
  alias Vxpipe.Console.FlowDialerJSON
  alias Vxpipe.Console.Test.FlowDialerPhone
  alias Vxpipe.Gateway.Dialer
  alias Vxpipe.Persistence.Repo
  alias Vxpipe.Persistence.Schema.{Call, DialerTransfer}

  @moduletag :integration
  @moduletag capture_log: true
  @sample "+1234567890"
  @line "+15550001000"
  @private "synthetic-credential-marker"

  setup do
    ctx = setup_editor() |> FlowDialerPhone.configure()
    %{ctx | options: Keyword.put(ctx.options, :sip_server_allowed?, fn _, _ -> true end)}
  end

  for type <- [:twilio, :sip] do
    @type_name type
    test "#{type} uses only the simulated origin through menu changes and hangup", ctx do
      connection = incoming(ctx, @type_name)
      ctx = saved(ctx, renamed(connection))
      {run, activation} = call(ctx)
      assert_identity(ctx, run, connection)
      transfer_and_hangup(ctx, run, activation, connection)
    end
  end

  for {first, next} <- [{:web, :telnyx}, {:telnyx, :web}] do
    @first first
    @next next
    test "editing #{first} to #{next} changes the next run and leaves the current one alone",
         ctx do
      first = incoming(ctx, @first)
      next = incoming(ctx, @next)
      ctx = saved(ctx, renamed(first))
      {run, activation} = call(ctx)
      assert_identity(ctx, run, first)
      options = Keyword.put(ctx.options, :flow_id, ctx.scope.flow_id)
      assert {:ok, saved} = Flows.save(ctx.tenant, renamed(next), options)
      assert saved.revision == 2
      transfer_and_hangup(ctx, run, activation, first)

      other = %{ctx | scope: %{ctx.scope | revision: saved.revision}}
      {:ok, pending} = Dialer.prepare(other.scope, other.options)
      assert FlowDialerJSON.render(pending).caller_number == number(next)
      {:ok, _} = Dialer.stop(other.scope, pending.id, :cancelled, other.options)
      assert_identity(ctx, run, first)
      {redial, _} = call(other)
      refute redial.run_id == run.run_id
      assert_identity(other, redial, next)
      {:ok, _} = Dialer.stop(other.scope, redial.id, :hangup, other.options)
      await(other, redial.id, :ended)
      assert_identity(other, redial, next)
      assert {:error, :not_found} = Dialer.observe(ctx.scope, run.id, nil, ctx.options)
    end
  end

  defp call(ctx) do
    %{run: run} = ready(ctx)
    {client, channel, offer} = make_offer()
    {:ok, answer} = Dialer.offer(ctx.scope, run.id, offer, ctx.options)
    connect(client, channel, answer)
    %{activation_id: activation} = await(ctx, run.id, :connected)
    {run, activation}
  end

  defp transfer_and_hangup(ctx, run, activation, connection) do
    callback = press(run, activation, 1, "1")
    assert {:ok, %{status: :applied}} = Dialer.press(ctx.scope, run.id, callback, ctx.options)
    transfer = press(run, activation, 2, "6")
    assert {:ok, %{status: :pending}} = Dialer.press(ctx.scope, run.id, transfer, ctx.options)
    assert %{status: :applied} = settled(ctx, run.id, transfer)
    assert_identity(ctx, run, connection)
    {:ok, _} = Dialer.stop(ctx.scope, run.id, :hangup, ctx.options)
    await(ctx, run.id, :ended)
    assert_identity(ctx, run, connection)
  end

  defp assert_identity(ctx, run, connection) do
    expected = number(connection)
    assert {:ok, status} = Dialer.status(ctx.scope, run.id, ctx.options)
    assert FlowDialerJSON.render(status).caller_number == expected
    assert {:ok, observation} = Dialer.observe(ctx.scope, run.id, nil, ctx.options)
    call = observation.inspection.prepared_call
    assert call.entry_caller == "guest"
    assert call.incoming_from == expected
    assert call.caller_id_number == expected
    assert call.incoming_to == connection[:number]
    logical = call.plan.participants["guest"].connection
    assert to_string(logical.service) == connection.service
    assert logical.connection_type == connection[:connection_type]

    panel = FlowDialerJSON.render(observation).snapshot
    [%{"value" => %{"role" => "caller", "connection" => info}} | _] = panel["participants"]
    assert info["kind"] == if(expected, do: "phone", else: "webrtc")
    assert info["phone_number"] == expected
    %{"state" => "available", "value" => %{"sections" => sections}} = panel["variables"]
    %{"value" => caller} = sections["caller"]
    assert caller["phone_number"] == expected
    if is_nil(expected), do: refute(String.contains?(JSON.encode!(panel), @sample))

    {:ok, saved} = Flows.fetch(ctx.tenant, ctx.scope.flow_id, ctx.scope.revision, ctx.options)
    refute String.contains?(JSON.encode!(saved.source), @sample)

    refute String.contains?(JSON.encode!(panel), [
             @private,
             "pbx.example.test",
             "sip_credential_id"
           ])

    refute_received {:test_telephony_answer, _}
    refute_received {:test_telephony_dial, _}
    refute Repo.exists?(DialerTransfer)
    refute Repo.exists?(Call)
  end

  defp number(%{service: "web"}), do: nil
  defp number(_), do: @sample

  defp renamed(connection) do
    schema = %{type: "object", properties: %{"phone_number" => %{type: "string"}}}

    menu()
    |> put_in([:incoming_call, :caller], "guest")
    |> update_in([:participants], &Map.delete(&1, "visitor"))
    |> put_in([:participants, "guest"], %{type: "human", connection: connection})
    |> put_in([:call_variables, :sections, "caller"], %{schema: schema})
    |> put_in([:participants, "agent", :variable_permissions, "caller"], ["read"])
    |> put_in([:participants, "billing", :variable_permissions, "caller"], ["read"])
  end

  defp incoming(_, :web), do: %{service: "web", mode: "receive", admission: "start_call"}

  defp incoming(_, :telnyx),
    do: %{service: "saved-phone", mode: "receive", admission: "start_call", number: @line}

  defp incoming(ctx, :sip) do
    attrs = %{
      "name" => "Library",
      "server" => "pbx.example.test",
      "port" => 5061,
      "username" => "qa",
      "extension" => "2001",
      "password" => @private
    }

    {:ok, login} = SIPAccounts.save(ctx.tenant, attrs, ctx.options)

    %{
      service: login.service,
      connection_type: "sip",
      sip_credential_id: login.id,
      mode: "receive",
      admission: "start_call"
    }
  end

  defp incoming(ctx, :twilio) do
    sid = "AC" <> String.duplicate("0", 32)
    attrs = %{"account_sid" => sid, "auth_token" => @private}

    {:ok, credential} =
      ProviderCredentials.provision(
        ctx.tenant,
        "twilio",
        "office",
        "account_sid_auth_token",
        attrs,
        ctx.options
      )

    settings = %{
      "name" => "office",
      "ingress_key" => "office-" <> ctx.tenant,
      "provider" => "twilio",
      "provider_connection_id" => sid,
      "credential_id" => credential.id,
      "outbound_number" => @line,
      "answering_machine_detection" => "disabled"
    }

    {:ok, _} = TelephonyServices.register(ctx.tenant, settings, ctx.options)
    %{service: "office", mode: "receive", admission: "start_call", number: @line}
  end
end
