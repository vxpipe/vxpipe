defmodule Vxpipe.Console.FlowDialerController do
  @moduledoc false
  use Phoenix.Controller, formats: [:json]

  alias Vxpipe.Calls
  alias Vxpipe.Calls.Dialer.Scope
  alias Vxpipe.Console.{Endpoint, FlowDialerJSON, FlowDialerRequest}
  alias Vxpipe.Gateway.CallAdmission

  def execute(conn, %{"tenant_key" => tenant, "id" => flow, "operation" => op}) do
    actor = conn.assigns.user_principal

    result =
      with :ok <- Calls.authorize_flows(actor, :write, tenant),
           {:ok, editor, revision, request} <- FlowDialerRequest.decode(op, conn.body_params),
           {:ok, scope} <- Scope.new(actor, tenant, flow, revision, editor),
           {:ok, options} <- runtime() do
        FlowDialerRequest.execute(scope, op, request, options)
      end

    respond(conn, result)
  rescue
    _ -> respond(conn, {:error, :unavailable})
  catch
    :exit, _ -> respond(conn, {:error, :unavailable})
  end

  # The session plug may deny access before the action runs. A denied
  # reader must lose its review even if the role is restored immediately.
  @doc false
  def forbidden(conn, actor) do
    with %{"tenant_key" => tenant, "id" => flow, "operation" => op} <- conn.path_params,
         {:ok, editor, revision, %{"request_id" => id}} <-
           FlowDialerRequest.decode(op, conn.body_params),
         {:ok, scope} <- Scope.for_cleanup(actor, tenant, flow, revision, editor),
         {:ok, options} <- runtime() do
      Vxpipe.Gateway.Dialer.denied(scope, id, options)
    end

    :ok
  end

  # Use the same telephony registry, transports and runtime as ordinary
  # admission. The private owner supplies its own archive and recording policy.
  defp runtime do
    case Endpoint.config(:gateway_mount) do
      %{
        endpoint: %{
          router: %{
            call_admission: %{enabled: true, backend: {CallAdmission, options}},
            rtvi: rtvi
          }
        }
      } ->
        {:ok, Keyword.put(options, :webrtc, Map.to_list(rtvi))}

      _ ->
        {:error, :unavailable}
    end
  end

  defp respond(conn, {:error, :preview_in_progress}) do
    conn
    |> Plug.Conn.put_resp_header("retry-after", "10")
    |> put_status(409)
    |> json(%{error: %{code: :preview_in_progress, retry_after_seconds: 10}})
  end

  defp respond(conn, {:error, reason}) do
    {status, error} = FlowDialerJSON.error(reason)
    conn |> put_status(status) |> json(%{error: error})
  end

  defp respond(conn, :ok), do: json(conn, %{discarded: true})
  defp respond(conn, {:ok, value}), do: json(conn, FlowDialerJSON.render(value))
end
