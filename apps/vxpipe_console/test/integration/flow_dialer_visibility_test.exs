defmodule Vxpipe.Console.Integration.FlowDialerVisibilityTest do
  use Vxpipe.Console.Test.PlatformEndpointCase, async: false
  import Phoenix.ConnTest, only: [get: 2, json_response: 2]
  import Vxpipe.Console.Test.FlowDialer
  import Vxpipe.Console.Test.FlowDialerHTTP, only: [connection: 1, use_identity: 0]

  alias Vxpipe.CallEngine.LiveInspection.Buffer
  alias Vxpipe.Calls
  alias Vxpipe.Gateway.{Dialer, Probe}
  alias Vxpipe.Persistence.Dialer.Store

  alias Vxpipe.Persistence.{
    ArchiveStore,
    ArtifactStore,
    CallDetailsInspectionStore,
    InspectionStore,
    LatencyStore,
    Repo
  }

  @endpoint Vxpipe.Console.Endpoint
  @moduletag :integration
  @moduletag capture_log: true

  test "only the editor can see and control a preview alongside other calls to the flow", data do
    ctx = context(data)
    public = ordinary_and_probe(ctx)
    assert_visible(ctx, public)

    %{run: run} = ready(ctx)
    assert_hidden(ctx, run)
    {client, channel, offer} = make_offer()
    {:ok, answer} = Dialer.offer(ctx.scope, run.id, offer, ctx.options)
    connect(client, channel, answer)
    await(ctx, run.id, :connected)
    assert_visible(ctx, public)
    assert_hidden(ctx, run)

    assert {:ok, %{inspection: %{call: %{state: :running}}}} =
             Dialer.observe(ctx.scope, run.id, nil, ctx.options)

    {:ok, _} = Dialer.stop(ctx.scope, run.id, :hangup, ctx.options)
    await(ctx, run.id, :ended)
    assert_hidden(ctx, run)
    assert_visible(ctx, public)

    %{run: failed} = ready(ctx)
    invalid = %ExWebRTC.SessionDescription{type: :offer, sdp: "invalid"}
    assert {:error, :media_failed} = Dialer.offer(ctx.scope, failed.id, invalid, ctx.options)
    await(ctx, failed.id, :ended)
    assert_hidden(ctx, failed)
    assert_visible(ctx, public)

    assert {:ok, %{inspection: %{call: %{state: :ended}}}} =
             Dialer.observe(ctx.scope, run.id, nil, ctx.options)

    assert {:ok, 1} = Store.purge(Repo, run.expires_at, 64)
    assert {:error, :not_found} = Dialer.observe(ctx.scope, run.id, nil, ctx.options)
    assert {:ok, _} = Dialer.status(ctx.scope, failed.id, ctx.options)
    assert {:ok, 1} = Store.purge(Repo, failed.expires_at, 64)
    assert {:error, :not_found} = Dialer.start(ctx.scope, failed.id, ctx.options)
    assert_visible(ctx, public)
  end

  defp context(data) do
    use_identity()
    tenant = data.tenant.key

    options =
      Keyword.merge(Application.fetch_env!(:vxpipe_calls, Calls),
        latency_repository: {LatencyStore, Repo},
        call_details_inspection_repository: {CallDetailsInspectionStore, Repo},
        artifact_repository: {ArtifactStore, Repo},
        archive_repository: {ArchiveStore, Repo},
        inspection_repository: {InspectionStore, Repo}
      )

    Application.put_env(:vxpipe_calls, Calls, options)
    ctx = %{tenant: tenant, options: options} |> with_editor() |> saved()
    {:ok, published} = Calls.publish_flow(tenant, ctx.scope.flow_id, 1)
    [route] = published.routes
    {:ok, actor} = Calls.authenticate(tenant, data.key.secret, :calls)
    operator = editor(tenant, ~w(calls.read flows.read flows.write))

    Map.merge(ctx, %{
      operator: operator,
      actor: actor,
      secret: data.key.secret,
      oauth: data.oauth.access_token,
      route: route.key,
      base: "/api/tenants/#{tenant}",
      session: session(data.oauth.access_token)
    })
  end

  defp ordinary_and_probe(ctx) do
    flow = ctx.scope.flow_id
    path = "#{ctx.base}/participants/#{ctx.route}/calls"
    name = "visibility-#{System.unique_integer([:positive])}"

    profile = %{
      "tenant" => ctx.tenant,
      "api_key_id" => ctx.actor.api_key_id,
      "participant" => ctx.route,
      "flow_id" => flow,
      "revision" => 1,
      "voice_id" => "library",
      "transcription" => true,
      "recording" => false
    }

    old = Application.fetch_env(:vxpipe_gateway, :qa_profiles)
    Application.put_env(:vxpipe_gateway, :qa_profiles, %{name => profile})

    on_exit(fn ->
      case old do
        {:ok, previous} -> Application.put_env(:vxpipe_gateway, :qa_profiles, previous)
        :error -> Application.delete_env(:vxpipe_gateway, :qa_profiles)
      end
    end)

    %{"call" => %{"id" => ordinary}} =
      rest_write(ctx.secret, :post, "#{ctx.base}/flows/#{flow}/calls", %{}) |> json_response(201)

    %{"call" => %{"call_id" => test}} =
      rest_write(ctx.secret, :post, path, %{}) |> json_response(201)

    input = %{diagnostics: %{profile: name, revision: 1, request_id: "visibility-probe"}}

    %{"call" => %{"call_id" => probe}, "diagnostics" => %{}} =
      rest_write(ctx.secret, :post, path, input) |> json_response(201)

    [{pid, _}] = Registry.lookup(Probe.Registry, {:call, ctx.tenant, probe})
    on_exit(fn -> DynamicSupervisor.terminate_child(Probe.Supervisor, pid) end)

    [probe, test, ordinary]
  end

  defp assert_visible(ctx, public) do
    path = "#{ctx.base}/calls?flow_id=#{ctx.scope.flow_id}"

    page =
      connection(ctx.operator.token) |> get("https://localhost" <> path) |> json_response(200)

    assert page["pagination"] == %{
             "page" => 1,
             "page_size" => 25,
             "total" => 3,
             "total_pages" => 1
           }

    assert Enum.map(page["calls"], & &1["id"]) == public

    for {id, n} <- Enum.with_index(public, 1) do
      {:ok, result} =
        Calls.list_operator_calls(ctx.operator.principal, ctx.tenant, limit: 1, page: n)

      assert result.total_pages == 3
      assert [%{id: ^id}] = result.calls
    end

    {:ok, %{calls: calls, next_cursor: cursor}} =
      Calls.list_calls(ctx.actor, [limit: 2] ++ ctx.options)

    assert is_binary(cursor)

    {:ok, %{calls: rest, next_cursor: nil}} =
      Calls.list_calls(ctx.actor, [cursor: cursor] ++ ctx.options)

    assert Enum.map(calls ++ rest, & &1.id) == public
  end

  defp assert_hidden(ctx, run) do
    id = run.run_id
    assert {:error, :call_not_live} = Buffer.snapshot(ctx.tenant, id)
    assert {:error, :not_found} = Calls.fetch_call(ctx.tenant, id, ctx.options)
    assert {:error, :call_not_found} = Calls.inspect_call(ctx.actor, id, ctx.options)

    assert {:error, :call_not_found} =
             Calls.fetch_operator_call(ctx.operator.principal, ctx.tenant, id)

    assert {:error, :call_not_found} = Calls.fetch_call_history(ctx.actor, id, ctx.options)
    path = "#{ctx.base}/calls/#{id}"

    for suffix <- [
          "",
          "/inspection",
          "/recordings/nonexistent",
          "/recording.wav",
          "/recording.mka",
          "/latency",
          "/details/#{Ecto.UUID.generate()}"
        ] do
      conn = connection(ctx.operator.token) |> get("https://localhost" <> path <> suffix)
      assert conn.status == 404, "#{suffix} returned #{conn.status}"
    end

    for {name, suffix, code} <- [
          {"create_join_token", "join-tokens", "call_route_not_found"},
          {"hangup_call", "hangup", "call_not_found"}
        ] do
      error = rest_write(ctx.secret, :post, "#{path}/#{suffix}", %{}) |> json_response(404)
      assert error["error"]["code"] == code

      result =
        tool(ctx.oauth, ctx.session, System.unique_integer([:positive]) + 1, name, %{
          tenant_key: ctx.tenant,
          call_id: id
        })

      assert result["isError"] == true
      assert result["structuredContent"] == error
    end
  end
end
