defmodule Vxpipe.Calls.VariablePatchesTest do
  use ExUnit.Case, async: true
  alias Vxpipe.Calls
  alias Vxpipe.Calls.PreparedCall

  @tenant "AAAAAAAAAAAAAAAA"
  @call "11111111-1111-4111-8111-111111111111"
  @id "22222222-2222-4222-8222-222222222222"
  @fields %{"crm" => ["name"]}
  @destination %{
    id: "destination",
    tenant: @tenant,
    revision: 1,
    fields: @fields,
    url: "https://example.com/crm"
  }
  @values %{"crm" => %{"name" => "Demo"}}
  @api %{"variables" => @values}
  @token "vxdr_" <> String.duplicate("a", 43)
  @response_digest :crypto.hash(:sha256, @token)
  @digest :crypto.hash(:sha256, "example")
  @target %{
    tenant_id: @tenant,
    call_id: @call,
    room_id: "room",
    incarnation_id: "incarnation",
    participant_key: "intake",
    participant_id: "part_intake",
    activation_id: "act_intake"
  }
  @registered %{expires_at: ~U[2099-01-01 10:00:00Z], target: @target, digest: nil, receipt: nil}
  @decision :crypto.hash(:sha256, :erlang.term_to_binary(@values, [:deterministic]))
  @failure %{
    request_id: @id,
    failed_at: ~U[2026-01-01 10:00:00.000000Z],
    failure_reason: :participant_unavailable
  }
  @receipt %{
    request_id: @id,
    success: false,
    global_revision: 1,
    section_revisions: %{"crm" => 1},
    committed_at: ~U[2026-01-01 10:00:00Z],
    queued_at: nil,
    superseded_at: nil,
    event_id: "event"
  }

  def data_request_target(@destination, @id) do
    send(self(), :resolved)
    Process.get(:response, {:ok, @target})
  end

  def data_request_target(_, _), do: {:error, :not_found}
  def fetch_api_key_by_digest(record, @digest), do: {:ok, record}
  def fetch_api_key_by_digest(_, _), do: {:error, :not_found}
  def fetch_call(call, @tenant, @call), do: {:ok, call}
  def fetch_call(_, _, _), do: {:error, :not_found}
  def fetch(scope, @tenant, "key", "flow"), do: scope

  def fetch(options, @response_digest, @id) do
    send(self(), :route_fetched)

    {:ok,
     Map.put(
       Keyword.get(options, :route, @registered),
       :destination,
       Keyword.get(options, :pin, @destination)
     )}
  end

  def fetch(_, _, _), do: {:error, :not_found}

  def record(options, @destination, digest, receipt) do
    send(self(), {:record, digest, receipt})
    Keyword.get(options, :record, {:ok, receipt})
  end

  def patch_variables(principal, id, values) do
    send(self(), {:applied, principal, id, values})
    {:ok, @receipt}
  end

  defp opts(overrides) do
    call =
      struct(PreparedCall,
        tenant_key: @tenant,
        id: @call,
        room_id: "room",
        incarnation_id: "incarnation",
        state: :running,
        flow_id: "flow",
        incarnation_binding_verified: true,
        plan: %{
          participants: %{"intake" => %{participant_id: "part_intake"}},
          data_requests: %{"intake" => %{destination: @destination}}
        }
      )

    key = %{tenant_key: @tenant, scopes: MapSet.new([:calls]), id: "key", revoked_at: nil}

    [
      data_request_repository: {__MODULE__, overrides},
      credential_repository: {__MODULE__, Map.merge(key, Keyword.get(overrides, :key, %{}))},
      call_repository: {__MODULE__, Map.merge(call, Keyword.get(overrides, :call, %{}))},
      variable_grant_repository: {__MODULE__, Keyword.get(overrides, :grant, {:ok, @fields})},
      variable_writer: __MODULE__
    ]
  end

  defp patch(token, body, key, overrides \\ []) do
    Calls.patch_variables(token, @tenant, @call, body, key, opts(overrides))
  end

  defp respond(overrides) do
    Calls.respond_to_data_request(@token, @id, @api, opts(overrides))
  end

  def respond(pid, "owner", @call, @response_digest, @id, @values) do
    send(pid, :routed)
    {:ok, @receipt}
  end

  test "a private callback is routed only to its authenticated owner and exact live writer" do
    route = Map.merge(@registered, %{origin: :flow_editor_dialer, owner: "owner"})

    options =
      opts(route: route, call: %{state: :ended})
      |> Keyword.put(:dialer_callback, {__MODULE__, self()})

    assert {:error, :not_found} =
             Calls.respond_to_data_request(
               "vxdr_" <> String.duplicate("x", 43),
               @id,
               @api,
               options
             )

    refute_received :routed
    assert {:ok, @receipt} = Calls.respond_to_data_request(@token, @id, @api, options)
    assert_received :routed
    refute_received :resolved

    run = %{
      run_id: @call,
      room_id: @target.room_id,
      incarnation_id: @target.incarnation_id,
      owner: "owner",
      state: :active,
      draft: %{tenant_key: @tenant},
      lease_until: @registered.expires_at,
      expires_at: @registered.expires_at
    }

    plan = %{
      origin: :flow_editor_dialer,
      participants: %{"intake" => %{participant_id: "part_intake"}},
      data_requests: %{"intake" => %{destination: @destination}}
    }

    callback = fn run, plan ->
      Calls.VariablePatches.respond_dialer(@response_digest, @id, @values, run, plan, options)
    end

    for changes <- [
          %{run_id: @id},
          %{incarnation_id: "other"},
          %{owner: "other"},
          %{state: :stopping},
          %{lease_until: ~U[2020-01-01 10:00:00Z]},
          %{draft: %{tenant_key: "other"}}
        ] do
      assert {:error, _} = callback.(Map.merge(run, changes), plan)
    end

    assert {:error, _} = callback.(run, %{plan | data_requests: %{}})
    assert {:error, _} = callback.(run, %{plan | origin: :ordinary})
    refute_received :resolved

    missing_check =
      Calls.VariablePatches.respond_dialer(@response_digest, @id, @values, run, plan, options)

    assert {:error, :expired} = missing_check
    refute_received {:applied, _, _, _}
    first_deadline = DateTime.add(@registered.expires_at, -1)
    current = Keyword.put(options, :dialer_check, fn -> :ok end)

    assert {:ok, @receipt} =
             Calls.VariablePatches.respond_dialer(
               @response_digest,
               @id,
               @values,
               %{run | lease_until: first_deadline},
               plan,
               current
             )

    assert_received {:applied,
                     %{
                       source: :data_request,
                       dialer_deadline: ^first_deadline,
                       destination: @destination,
                       call_id: @call
                     }, @id, @values}

    assert_received {:record, @decision, @receipt}
  end

  test "expiry while resolving the writer blocks application and cached results" do
    expired = Map.put(@registered, :dialer_deadline, DateTime.add(DateTime.utc_now(), -1))

    submit = fn route ->
      Calls.DataRequestResponses.submit(route, @destination, @id, @values, opts([]))
    end

    assert {:error, :expired} = submit.(expired)
    refute_received {:applied, _, _, _}
    Process.put(:response, {:ok, @target, {@decision, @receipt}})
    assert {:error, :expired} = submit.(%{expired | digest: @decision, receipt: @receipt})
    refute_received {:record, _, _}
  end

  test "authenticate a request token before looking up the original incarnation" do
    assert {:error, :unauthorized} = Calls.respond_to_data_request("invalid", @id, @api, opts([]))
    assert {:error, :unauthorized} = Calls.respond_to_data_request("example", @id, @api, opts([]))
    refute_received :route_fetched
    refute_received :resolved
    assert {:ok, @receipt} = respond([])
    assert_received :route_fetched
    assert_received :resolved
    assert_received {:record, @decision, @receipt}

    assert {:error, :expired} =
             respond(route: %{@registered | expires_at: ~U[2000-01-01 00:00:00Z]})

    assert_received {:applied,
                     %{
                       source: :data_request,
                       destination: @destination,
                       tenant_id: @tenant,
                       call_id: @call,
                       room_id: "room",
                       incarnation_id: "incarnation"
                     }, @id, @values}

    assert {:error, :not_found} = respond(pin: %{@destination | id: "other"})
    assert {:error, :not_found} = respond(pin: %{@destination | tenant: "BBBBBBBBBBBBBBBB"})
    assert {:error, :not_found} = respond(call: %{tenant_key: "BBBBBBBBBBBBBBBB"})
    assert {:error, :expired} = respond(call: %{incarnation_id: "new"})
    assert {:error, :expired} = respond(call: %{room_id: "new"})
    assert {:error, :not_found} = respond(call: %{plan: %{data_requests: %{}}})

    for id <- ["bad", @call],
        do:
          assert({:error, :not_found} = Calls.respond_to_data_request(@token, id, @api, opts([])))

    for field <- ["request_id", "source", "live", "tenant", "call_id"] do
      assert {:error, :invalid_patch} =
               Calls.respond_to_data_request(@token, @id, Map.put(@api, field, @id), opts([]))
    end

    refute_received {:applied, _, _, _}
  end

  test "a registered request needs the exact participant and a live, matching writer" do
    for target <- [
          %{@target | participant_key: "billing"},
          %{@target | participant_id: "part_billing"}
        ] do
      assert {:error, :not_found} = respond(route: %{@registered | target: target})
    end

    refute_received :resolved
    Process.put(:response, {:ok, %{@target | activation_id: "different"}})
    assert {:error, :unavailable} = respond([])
    Process.put(:response, {:error, :not_found})
    assert {:error, :unavailable} = respond([])
    assert {:error, :expired} = respond(call: %{state: :ended})
    Process.put(:response, {:error, :expired})
    assert {:error, :expired} = respond([])
    refute_received {:applied, _, _, _}
  end

  test "a lost acknowledgement persists the same reserved failure even after the participant returns" do
    Process.put(:response, {:ok, @target, {@decision, @failure}})
    assert {:error, :unavailable} = respond(record: {:error, :database_offline})
    assert_received {:record, @decision, @failure}
    assert {:ok, @failure} = respond([])
    assert_received {:record, @decision, @failure}
    row = %{@registered | receipt: @failure, digest: @decision}
    assert {:ok, @failure} = respond(route: row)
    assert {:error, :conflict} = respond(route: %{row | digest: @digest})
    refute_received {:applied, _, _, _}
    refute_received {:record, _, _}
  end

  test "read-only replays reconcile an advancing receipt without another room command" do
    row = %{@registered | receipt: @receipt, digest: @decision}
    Process.put(:response, {:ok, @target, {@decision, @receipt}})
    assert {:ok, @receipt} = respond(route: row)
    refute_received {:record, _, _}
    delivered = %{@receipt | queued_at: ~U[2026-01-01 10:00:02.000000Z]}
    Process.put(:response, {:ok, @target, {@decision, delivered}})
    assert {:ok, ^delivered} = respond(route: row)
    assert_received {:record, @decision, ^delivered}
    Process.put(:response, {:ok, @target, {@digest, delivered}})
    assert {:error, :conflict} = respond([])
    Process.put(:response, {:ok, @target})
    assert {:error, :unavailable} = respond(route: row)
    refute_received {:applied, _, _, _}
  end

  test "ordinary API writes require explicit tenant, calls scope, grant and key" do
    assert {:error, :forbidden} = patch("example", @api, "retry", grant: {:ok, %{}})
    assert {:ok, @receipt} = patch("example", @api, "retry")

    assert_received {:applied, %{source: :api, principal_id: "key", outputs: @fields}, "retry",
                     @values}

    assert {:error, :forbidden} = patch("example", @api, "retry", grant: {:error, :forbidden})

    assert {:error, :forbidden} =
             patch("example", @api, "retry", key: %{scopes: MapSet.new([:admin])})

    assert {:error, :forbidden} =
             patch("example", @api, "retry", key: %{tenant_key: "BBBBBBBBBBBBBBBB"})

    assert {:error, :unauthorized} = patch("bad", @api, "retry")

    assert {:error, :unauthorized} =
             patch("example", @api, "retry", key: %{revoked_at: DateTime.utc_now()})

    assert {:error, :invalid_patch} = patch("example", Map.put(@api, "request_id", @id), "retry")

    for id <- [nil, "", "bad\n", String.duplicate("a", 257)] do
      assert {:error, :invalid_patch} = patch("example", @api, id)
    end

    refute_received {:applied, _, _, _}
  end

  test "a lost, hanging up, ended or unbound call has no archive fallback" do
    for changes <- [
          %{state: :ended},
          %{state: :failed},
          %{hangup_requested_at: DateTime.utc_now()}
        ] do
      assert {:error, :expired} = respond(call: changes)
    end

    for changes <- [
          %{state: :admitting},
          %{incarnation_id: nil},
          %{incarnation_binding_verified: false}
        ] do
      assert {:error, :unavailable} = respond(call: changes)
    end

    refute_received {:applied, _, _, _}
  end
end
