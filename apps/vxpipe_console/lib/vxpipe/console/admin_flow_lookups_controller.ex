defmodule Vxpipe.Console.AdminFlowLookupsController do
  @moduledoc false
  use Phoenix.Controller, formats: [:json]

  alias Vxpipe.Console.ModelPricing

  def index(conn, %{"tenant_key" => tenant}) do
    actor = conn.assigns.user_principal

    case Vxpipe.Calls.list_flow_editor_lookups(actor, tenant) do
      {:ok, lookups} ->
        can_edit = Vxpipe.Calls.authorize_flows(actor, :write, tenant) == :ok

        json(
          conn,
          Map.merge(lookups, %{can_edit: can_edit, model_prices: ModelPricing.snapshot()})
        )

      {:error, :tenant_not_found} ->
        conn |> put_status(404) |> json(%{error: %{code: "tenant_not_found"}})

      {:error, _reason} ->
        unavailable(conn)
    end
  rescue
    _error -> unavailable(conn)
  catch
    :exit, _reason -> unavailable(conn)
  end

  defp unavailable(conn),
    do: conn |> put_status(503) |> json(%{error: %{code: "flow_lookups_unavailable"}})
end
