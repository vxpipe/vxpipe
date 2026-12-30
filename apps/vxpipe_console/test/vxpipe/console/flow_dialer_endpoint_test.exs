defmodule Vxpipe.Console.FlowDialerEndpointTest do
  use ExUnit.Case, async: false

  import Vxpipe.Console.Test.FlowDialer
  import Vxpipe.Console.Test.FlowDialerHTTP
  import Plug.Conn
  import Phoenix.ConnTest, only: [json_response: 2]
  alias Vxpipe.Calls.PublicId
  alias Vxpipe.Persistence.{Dialer.Store, Repo}
  alias Vxpipe.Persistence.Schema.{Call, DialerRun}
  @moduletag capture_log: true

  setup do
    setup_editor() |> saved() |> mounted()
  end

  test "only an authenticated editor with write access to this tenant can prepare", c do
    assert action(%{c | token: nil}, :prepare, %{}, 401)["error"]["code"] == "session_required"

    for user <- [
          editor(c.tenant, ["flows.read"]),
          editor(c.tenant, ["calls.read"]),
          editor(c.tenant, ~w(flows.read flows.write), "read")
        ] do
      assert action(%{c | token: user.token}, :prepare, %{}, 403)["error"]["code"] == "forbidden"
    end

    wrong = %{c | tenant: PublicId.tenant_key()}
    assert action(wrong, :prepare, %{}, 403)["error"]["code"] == "forbidden"
    api = connection(c.token) |> put_req_header("authorization", "Bearer test")

    assert json_response(dispatch_dialer(c, :prepare, %{}, api), 401)["error"]["code"] ==
             "session_required"

    assert_raise Plug.CSRFProtection.InvalidCSRFTokenError, fn ->
      dispatch_dialer(c, :prepare, %{}, delete_req_header(connection(c.token), "x-csrf-token"))
    end

    refute Repo.exists?(DialerRun)
    conn = dispatch_dialer(c, :prepare)
    assert get_resp_header(conn, "cache-control") == ["private, no-store"]
    assert get_resp_header(conn, "referrer-policy") == ["no-referrer"]

    assert %{"state" => "prepared", "request_id" => id, "run_id" => nil, "caller_number" => nil} =
             json_response(conn, 200)

    assert {:ok, %{state: :prepared, lease_until: nil}} =
             Store.fetch(Repo, c.scope, id, &DateTime.utc_now/0)

    refute Repo.exists?(Call)
  end

  defdelegate definition(), to: Vxpipe.CallEngine.Tool.DelayedReport
  defdelegate execute(args, context), to: Vxpipe.CallEngine.Tool.DelayedReport

  test "a second preparation can detect a change of binding while permission is pending", c do
    name = "prepare_background_report"

    source =
      put_in(c.source, [:participants, "agent", :tools], %{name => %{type: "host", tool: name}})

    bind = fn implementation ->
      Keyword.put(c.options, :registries, %{host_tools: %{name => implementation}})
    end

    ctx =
      %{c | options: bind.(Vxpipe.CallEngine.Tool.DelayedReport)} |> saved(source) |> mounted()

    first = action(ctx, :prepare)
    second = action(ctx, :prepare)
    assert is_binary(first["binding"])
    assert first["request_id"] != second["request_id"]
    assert first["binding"] == second["binding"]
    refute Map.has_key?(first, "binding_digest")

    changed = mounted(%{ctx | options: bind.(__MODULE__)})
    third = action(changed, :prepare)
    assert third["binding"] != first["binding"]
    assert third["revision"] == first["revision"]

    assert action(changed, :start, %{request_id: first["request_id"]}, 409)["error"]["code"] ==
             "stale_bindings"

    refute Repo.exists?(Call)
  end

  test "unknown fields cannot change the call, supply another identity, or leak through errors or logs",
       c do
    import ExUnit.CaptureLog

    log =
      capture_log([level: :debug], fn ->
        for fields <- [
              %{user_id: c.user.public_id},
              %{caller_number: "+1234567890"},
              %{request_id: PublicId.uuid()},
              %{draft: %{}},
              %{revision: 0},
              %{editor: "x"},
              %{extra: "hidden-input"}
            ] do
          assert action(c, :prepare, fields, 400) == %{"error" => %{"code" => "invalid_request"}}
        end

        assert action(c, :start, %{}, 400)["error"]["code"] == "invalid_request"

        assert action(c, :stop, %{request_id: PublicId.uuid(), reason: "expired"}, 400)["error"][
                 "code"
               ] == "invalid_request"

        assert action(c, :observe, %{request_id: PublicId.uuid(), cursor: -1}, 400)["error"][
                 "code"
               ] == "invalid_request"

        assert action(c, :offer, %{request_id: PublicId.uuid(), sdp: "sensitive-media"}, 404)[
                 "error"
               ]["code"] == "not_found"
      end)

    for secret <- [c.token, c.tab, "sensitive-media", "hidden-input"], do: refute(log =~ secret)
    refute Repo.exists?(DialerRun)
  end

  test "a write-only editor receives pinned identity, revision and limits without a room or token",
       c do
    write = editor(c.tenant, ["flows.write"])
    result = action(%{c | token: write.token}, :prepare)
    assert result["revision"] == 1
    assert result["max_duration_ms"] == 1_800_000
    assert result["prepared_until"] == result["expires_at"]
    assert result["server_time"] < result["expires_at"]
    assert result["caller_number"] == nil
    refute Map.has_key?(result, "join_token")
    refute Map.has_key?(result, "session_id")
    refute Map.has_key?(result, "source_digest")
    refute Map.has_key?(result, "room_id")
    assert result["run_id"] == nil
  end

  test "rejects a stale head and reachable browser staff before a room is opened", c do
    %{"request_id" => id} = action(c, :prepare)

    staff = %{
      type: "human",
      connection: %{service: "web", mode: "receive", admission: "transfer"}
    }

    next =
      c.source
      |> put_in([:participants, "desk"], staff)
      |> put_in([:participants, "agent", :transfers], ["desk"])

    {:ok, _} =
      Vxpipe.Calls.Flows.save(c.tenant, next, Keyword.put(c.options, :flow_id, c.scope.flow_id))

    assert action(c, :start, %{request_id: id}, 409)["error"]["code"] == "stale_revision"
    assert action(c, :prepare, %{}, 409)["error"]["code"] == "stale_revision"
    assert action(c, :prepare, %{revision: 2}, 422)["error"]["code"] == "web_staff_unsupported"
    assert [%{state: :prepared, run_id: nil}] = Repo.all(DialerRun)
    refute Repo.exists?(Call)
  end

  test "HTTP denial clears only the exact review even if the role is restored immediately", c do
    import Ecto.Query
    alias Vxpipe.Persistence.Schema.IdentityRolePermission
    ctx = %{c | options: Keyword.put(c.options, :dialer_check_ms, 30_000)}
    %{run: run} = ready(ctx)
    req = %{request_id: run.id, cursor: nil}
    action(ctx, :stop, %{request_id: run.id, reason: "hangup"})
    await(ctx, run.id, :ended)
    assert action(ctx, :observe, req)["run_id"] == run.run_id

    for reader <- [%{ctx | tab: PublicId.uuid()}, ctx] do
      {1, _} =
        Repo.delete_all(
          from(grant in IdentityRolePermission,
            where: grant.role_id == ^ctx.role.id and grant.permission_key == "flows.write"
          )
        )

      assert action(reader, :observe, req, 403)["error"]["code"] == "forbidden"

      Repo.insert_all(IdentityRolePermission, [
        %{role_id: ctx.role.id, permission_key: "flows.write", scope: "assigned_tenants"}
      ])

      if reader.tab == ctx.tab do
        assert action(ctx, :observe, req, 404)["error"]["code"] == "not_found"
      else
        assert action(ctx, :observe, req)["run_id"] == run.run_id
      end
    end
  end

  test "a pre-grant cancellation and a delayed start share the same attempt", c do
    %{"request_id" => id} = action(c, :prepare)
    req = %{request_id: id}
    assert action(c, :status, req)["state"] == "prepared"
    assert action(c, :stop, Map.put(req, :reason, "cancelled"))["state"] == "ended"

    assert %{"state" => "ended", "run_id" => nil, "reason" => "cancelled"} =
             action(c, :start, req)

    assert action(c, :discard, req) == %{"discarded" => true}
    refute Repo.exists?(Call)
  end

  test "only the initiating editor can start, renew, review and stop a saved revision", c do
    %{"request_id" => id} = action(c, :prepare)
    req = %{request_id: id}

    assert %{"state" => "starting", "run_id" => run_id, "expires_at" => expiry} =
             action(c, :start, req)

    assert is_binary(run_id)
    assert {:ok, run} = Store.fetch(Repo, c.scope, id, &DateTime.utc_now/0)
    track(run)
    await(c, id, :awaiting_offer)
    assert action(c, :start, req)["run_id"] == run_id
    assert action(c, :status, req)["media"] == "awaiting_offer"
    assert action(c, :renew, req)["expires_at"] == expiry

    assert %{
             "server_time" => observed_at,
             "snapshot" => %{
               "call" => %{"id" => ^run_id, "recording" => "not_requested"},
               "participants" => [_ | _]
             }
           } =
             action(c, :observe, Map.put(req, :cursor, nil))

    assert {:ok, at, 0} = DateTime.from_iso8601(observed_at)
    assert DateTime.compare(at, run.created_at) != :lt

    tab = %{c | tab: PublicId.uuid()}
    other = %{c | token: editor(c.tenant).token}

    for stranger <- [tab, other],
        {op, fields} <- [
          start: req,
          status: req,
          renew: req,
          stop: Map.put(req, :reason, "hangup"),
          observe: Map.put(req, :cursor, nil),
          offer: Map.put(req, :sdp, "fake"),
          discard: req,
          key_status: Map.put(req, :command_id, "1." <> PublicId.uuid())
        ] do
      assert action(stranger, op, fields, 404) == %{"error" => %{"code" => "not_found"}}
    end

    %{"request_id" => competing} = action(tab, :prepare)
    busy = dispatch_dialer(tab, :start, %{request_id: competing})
    assert get_resp_header(busy, "retry-after") == ["10"]

    assert json_response(busy, 409) == %{
             "error" => %{"code" => "preview_in_progress", "retry_after_seconds" => 10}
           }

    refute busy.resp_body =~ run_id
    assert action(c, :stop, Map.put(req, :reason, "hangup"))["state"] == "stopping"
    await(c, id, :ended)
    assert action(c, :status, req)["state"] == "ended"
    assert action(c, :discard, req)["discarded"]
    assert action(c, :observe, Map.put(req, :cursor, nil), 404)["error"]["code"] == "not_found"
    refute Repo.exists?(Call)
  end

  test "leaving ends the exact call and retires the review with one request", ctx do
    ctx = %{ctx | options: Keyword.put(ctx.options, :dialer_check_ms, 30_000)}
    %{run: run} = ready(ctx)
    req = %{request_id: run.id, reason: "hangup"}
    [{owner, _}] = Registry.lookup(Vxpipe.Gateway.Dialer.Registry, run.run_id)
    ref = Process.monitor(owner)
    assert action(%{ctx | tab: PublicId.uuid()}, :leave, req, 404)["error"]["code"] == "not_found"
    assert action(ctx, :status, %{request_id: run.id})["state"] == "active"
    assert action(ctx, :leave, req) == %{"discarded" => true}

    assert action(ctx, :observe, %{request_id: run.id, cursor: nil}, 404)["error"]["code"] ==
             "not_found"

    assert_receive {:DOWN, ^ref, :process, ^owner, _}, 4000
    assert %{state: :ended, reason: :hangup, review_replaced: true} = Repo.get!(DialerRun, run.id)
    assert action(ctx, :leave, req) == %{"discarded" => true}
  end

  test "leaving before a delayed start fences it, including a retry after the browser is gone",
       c do
    %{"request_id" => id} = action(c, :prepare)
    req = %{request_id: id, reason: "cancelled"}
    assert action(c, :leave, req) == %{"discarded" => true}
    assert action(c, :leave, req) == %{"discarded" => true}
    assert %{"state" => "ended", "run_id" => nil} = action(c, :start, %{request_id: id})
    assert %{state: :ended, reason: :cancelled, review_replaced: true} = Repo.get!(DialerRun, id)
  end
end
