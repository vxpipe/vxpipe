defmodule Vxpipe.Console.EditorCreationTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Vxpipe.Console.Test.FlowDialer
  import Vxpipe.Console.Test.FlowDialerHTTP, only: [connection: 1, mounted: 1]

  alias Vxpipe.Calls.PublicId
  alias Vxpipe.Persistence.{FlowStore, Repo}
  @endpoint Vxpipe.Console.Endpoint
  @moduletag capture_log: true

  setup do
    ctx = setup_editor() |> mounted()

    Phoenix.Config.put(
      @endpoint,
      :gateway_mount,
      Vxpipe.Gateway.HTTP.Mount.init(
        flow_authoring: [
          enabled: true,
          backend: {Vxpipe.Gateway.FlowAuthoring, ctx.options},
          browser_auth: {Vxpipe.Console.ProductAPIAuthentication, []}
        ]
      )
    )

    Map.put(ctx, :creation, PublicId.uuid())
  end

  test "a lost first save response and retry acknowledge the same immutable draft", ctx do
    first = save(ctx, source(), 201)
    second = save(ctx, source(), 201)
    assert first["flow"]["flow_id"] == second["flow"]["flow_id"]
    assert second["flow"]["revision"] == 1
    refute Map.has_key?(second["flow"], "flow_definition")
    refute JSON.encode!(second) =~ ctx.creation
    assert {:ok, [id]} = FlowStore.find_by_original_name(Repo, ctx.tenant, source().name)
    assert {:ok, 2} = FlowStore.next_revision(Repo, ctx.tenant, id)
    assert save(ctx, %{source() | name: "Different"}, 409)["error"]["code"] == "revision_conflict"
    assert {:ok, []} = FlowStore.find_by_original_name(Repo, ctx.tenant, "Different")

    assert {:ok, _} =
             Vxpipe.Calls.Flows.save(
               ctx.tenant,
               %{source() | name: "Latest"},
               Keyword.put(ctx.options, :flow_id, id)
             )

    assert %{"flow" => %{"flow_id" => ^id, "revision" => 1}} = save(ctx, source(), 201)
    assert {:ok, 3} = FlowStore.next_revision(Repo, ctx.tenant, id)
  end

  test "separate editors may create identical flows and a replay checks current authority", ctx do
    original = save(ctx, source(), 201)["flow"]["flow_id"]
    another = save(%{ctx | creation: PublicId.uuid()}, source(), 201)["flow"]["flow_id"]
    refute original == another
    other = editor(ctx.tenant)

    refute save(%{ctx | token: other.token}, source(), 201)["flow"]["flow_id"] in [
             original,
             another
           ]

    reader = editor(ctx.tenant, ["flows.read"])

    assert save(%{ctx | token: reader.token}, source(), 403)["error"]["code"] ==
             "authoring_forbidden"

    assert save(%{ctx | creation: "invalid"}, source(), 400)["error"]["code"] == "invalid_request"
  end

  test "an editor creation header cannot select a flow ID, publish, or turn a machine write into a replay",
       ctx do
    id = save(ctx, source(), 201)["flow"]["flow_id"]
    path = "https://localhost/api/tenants/#{ctx.tenant}/flows"

    browser = fn ->
      Plug.Conn.put_req_header(connection(ctx.token), "x-vxpipe-creation-id", ctx.creation)
    end

    request = JSON.encode!(%{flow_definition: source()})

    assert json_response(put(browser.(), path <> "/" <> id, request), 400)["error"]["code"] ==
             "invalid_request"

    assert json_response(post(browser.(), path <> "/#{id}/revisions/1/publish", "{}"), 400)[
             "error"
           ]["code"] == "invalid_request"

    {:ok, key} =
      Vxpipe.Calls.Administration.issue_api_key(ctx.tenant, "test writer", [:admin], ctx.options)

    api = Plug.Conn.put_req_header(browser.(), "authorization", "Bearer " <> key.secret)
    assert json_response(post(api, path, request), 400)["error"]["code"] == "invalid_request"
    assert {:ok, 2} = FlowStore.next_revision(Repo, ctx.tenant, id)
  end

  defp save(ctx, source, status) do
    path = "https://localhost/api/tenants/#{ctx.tenant}/flows"

    connection(ctx.token)
    |> Plug.Conn.put_req_header("x-vxpipe-creation-id", ctx.creation)
    |> post(path, JSON.encode!(%{flow_definition: source, prompt_mentions_version: 1}))
    |> json_response(status)
  end
end
