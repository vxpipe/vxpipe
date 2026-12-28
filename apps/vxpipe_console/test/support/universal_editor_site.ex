defmodule Vxpipe.Console.Test.UniversalEditorSite do
  @moduledoc "Loopback-only browser fixture using the production editor API routes."
  @behaviour Plug

  import Plug.Conn
  alias Vxpipe.Gateway.HTTP.{FlowReads, FlowWrites}

  def init(options), do: options

  def call(%{method: "GET", request_path: "/"} = conn, options) do
    html = """
    <!doctype html><html lang="en"><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width,initial-scale=1">
    <title>Universal reply editor acceptance</title>
    <link rel="stylesheet" href="/assets/admin-ui.css">
    <link rel="stylesheet" href="/__editor/editor.css">
    <script type="module" src="/__editor/editor.js"></script></head>
    <body><div id="root"></div></body></html>
    """

    _ = options
    conn |> put_resp_content_type("text/html") |> send_resp(200, html)
  end

  def call(%{method: "GET", request_path: "/__editor/bootstrap"} = conn, options) do
    json(conn, options.bootstrap)
  end

  def call(%{method: "GET", path_info: ["__editor" | _]} = conn, options) do
    Plug.Static.call(conn, Plug.Static.init(at: "/__editor", from: options.assets))
  end

  def call(%{method: "GET", path_info: ["assets" | _]} = conn, _options) do
    Plug.Static.call(
      conn,
      Plug.Static.init(
        at: "/assets",
        from: Application.app_dir(:vxpipe_console, "priv/static/assets")
      )
    )
  end

  def call(
        %{path_info: ["api", "tenants", tenant, "flows" | segments]} = conn,
        %{tenant: tenant} = options
      ) do
    auth = [enabled: true, browser_auth: {__MODULE__, options.authority}]
    conn = Plug.Parsers.call(conn, Plug.Parsers.init(parsers: [:json], json_decoder: JSON))

    result =
      case conn.method do
        "GET" -> FlowReads.route(conn, FlowReads.init(auth), tenant, segments)
        _ -> FlowWrites.route(conn, FlowWrites.init(auth), :tenant, tenant, segments)
      end

    if result.status in [200, 201] and conn.method in ["POST", "PUT"] do
      send(options.owner, {:universal_editor_write, result.status})
    end

    result
  end

  def call(conn, _options), do: send_resp(conn, 404, "not found")

  def authenticate(conn, authority), do: {:ok, conn, authority}

  defp json(conn, value),
    do: conn |> put_resp_content_type("application/json") |> send_resp(200, JSON.encode!(value))
end
