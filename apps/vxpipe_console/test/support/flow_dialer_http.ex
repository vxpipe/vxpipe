defmodule Vxpipe.Console.Test.FlowDialerHTTP do
  @moduledoc false

  import ExUnit.Callbacks
  import Phoenix.ConnTest
  import Plug.Conn
  alias Vxpipe.Persistence.{IdentityRoleStore, IdentitySessionStore, IdentityUserStore}
  @endpoint Vxpipe.Console.Endpoint

  def mounted(ctx) do
    use_identity()
    mount = @endpoint.config(:gateway_mount)
    on_exit(fn -> Phoenix.Config.put(@endpoint, :gateway_mount, mount) end)

    Phoenix.Config.put(
      @endpoint,
      :gateway_mount,
      Vxpipe.Gateway.HTTP.Mount.init(
        call_admission: [enabled: true, backend: {Vxpipe.Gateway.CallAdmission, ctx.options}]
      )
    )

    ctx
  end

  def use_identity do
    dependencies = Application.get_env(:vxpipe_identity, :dependencies)

    on_exit(fn ->
      if dependencies,
        do: Application.put_env(:vxpipe_identity, :dependencies, dependencies),
        else: Application.delete_env(:vxpipe_identity, :dependencies)
    end)

    Application.put_env(:vxpipe_identity, :dependencies, %{
      users: IdentityUserStore,
      roles: IdentityRoleStore,
      sessions: IdentitySessionStore
    })
  end

  def endpoint(ctx, operation),
    do:
      "https://localhost/admin/api/tenants/#{ctx.tenant}/flows/#{ctx.scope.flow_id}/dialer/#{operation}"

  def connection(token) do
    csrf = Plug.CSRFProtection.get_csrf_token()

    build_conn()
    |> Plug.Test.init_test_session(%{
      "vxpipe_user_session" => token,
      "_csrf_token" => Plug.CSRFProtection.dump_state()
    })
    |> then(&%{&1 | private: Map.delete(&1.private, :plug_skip_csrf_protection)})
    |> put_req_header("x-csrf-token", csrf)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("accept", "application/json")
  end

  def dispatch_dialer(ctx, operation, fields \\ %{}, conn \\ nil) do
    body = Map.merge(%{editor: ctx.tab, revision: ctx.scope.revision}, fields)
    post(conn || connection(ctx.token), endpoint(ctx, operation), JSON.encode!(body))
  end

  def action(ctx, operation, fields \\ %{}, status \\ 200),
    do: json_response(dispatch_dialer(ctx, operation, fields), status)
end
