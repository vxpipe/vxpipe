defmodule Vxpipe.Calls.VariablePatches do
  @moduledoc "Authenticates machine writers and targets the existing verified call incarnation."
  alias Vxpipe.Calls.{
    ApiKeyAuthentication,
    DataRequestResponses,
    PreparedCall,
    Principal,
    ProviderAuth,
    Repositories
  }

  alias Vxpipe.Calls.Dialer.Run

  @uuid ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/

  def respond(token, id, body, options) do
    with {:ok, digest} <- response_digest(token),
         :ok <- identifier(id),
         {:ok, fields} <- variables(body),
         {:ok, request} <- authenticated(options, digest, id) do
      respond_to(request, digest, id, fields, options)
    else
      error -> failure(error)
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    _, _ -> {:error, :unavailable}
  end

  defp authenticated(options, digest, id) do
    with {:ok, registered} <- Repositories.fetch(options, :data_request_repository),
         {:ok, %{destination: %{tenant: tenant}, target: %{tenant_id: tenant}} = request} <-
           Repositories.call(registered, :fetch, [digest, id]),
         :ok <- unexpired(DateTime.compare(request.expires_at, DateTime.utc_now())) do
      {:ok, request}
    else
      error -> failure(error)
    end
  end

  defp respond_to(
         %{origin: :flow_editor_dialer, owner: node, target: target},
         digest,
         id,
         fields,
         options
       ) do
    with {:ok, router} <- Repositories.fetch(options, :dialer_callback) do
      Repositories.call(router, :respond, [node, target.call_id, digest, id, fields])
    else
      _ -> {:error, :unavailable}
    end
  end

  defp respond_to(%{target: target, destination: destination} = request, _, id, fields, options)
       when not is_map_key(request, :origin) do
    with {:ok, call} <- fetch_call(target.tenant_id, target.call_id, options),
         :ok <- authorize_response(destination, target, call.plan),
         :ok <- active(call),
         :ok <-
           original(target.room_id == call.room_id, target.incarnation_id == call.incarnation_id) do
      DataRequestResponses.submit(request, destination, id, fields, options)
    else
      error -> failure(error)
    end
  end

  defp respond_to(_, _, _, _, _), do: {:error, :not_found}

  @doc "Reauthenticate on the run owner, including after a cross-node handoff."
  def respond_dialer(digest, id, fields, run, plan, options) do
    with true <- plan.origin == :flow_editor_dialer and run.state == :active,
         {:ok, %{origin: :flow_editor_dialer, target: target, destination: pin} = request} <-
           authenticated(options, digest, id),
         true <- Run.live?(run, DateTime.utc_now()),
         true <-
           private_target?(
             run.owner == request.owner,
             run.draft.tenant_key == target.tenant_id,
             run.run_id == target.call_id
           ),
         :ok <-
           original(target.room_id == run.room_id, target.incarnation_id == run.incarnation_id),
         :ok <- authorize_response(pin, target, plan) do
      deadline = Enum.min([run.lease_until, run.expires_at, request.expires_at], DateTime)

      DataRequestResponses.submit(
        Map.merge(request, %{dialer_deadline: deadline, dialer_check: options[:dialer_check]}),
        pin,
        id,
        fields,
        options
      )
    else
      false -> {:error, :expired}
      error -> failure(error)
    end
  end

  @doc false
  def private_target?(owner, tenant, run), do: owner and tenant and run

  @doc false
  def original(true, true), do: :ok
  def original(_, _), do: {:error, :expired}

  def patch(token, tenant, call_id, body, key, options) do
    with :ok <- ProviderAuth.tenant_key(tenant),
         {:ok, actor} <- authenticate(token, tenant, options),
         :ok <- retry_key(key),
         {:ok, fields} <- variables(body),
         {:ok, call} <- fetch_call(tenant, call_id, options),
         {:ok, scope} <- authorize(actor, call, options),
         :ok <- active(call) do
      principal =
        Map.merge(scope, %{
          tenant_id: tenant,
          call_id: call.id,
          room_id: call.room_id,
          incarnation_id: call.incarnation_id
        })

      writer = Keyword.get(options, :variable_writer, Vxpipe.CallEngine)
      writer.patch_variables(principal, key, fields)
    else
      error -> failure(error)
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    _, _ -> {:error, :unavailable}
  end

  defp failure({:error, :invalid_tenant_key}), do: {:error, :not_found}

  defp failure({:error, reason})
       when reason in [:unauthorized, :forbidden, :expired, :invalid_patch, :not_found],
       do: {:error, reason}

  defp failure({:ok, _}), do: {:error, :not_found}
  defp failure(_), do: {:error, :unavailable}

  @doc false
  def unexpired(:gt), do: :ok
  def unexpired(_), do: {:error, :expired}

  defp response_digest("vxdr_" <> <<_::binary-size(43)>> = token),
    do: {:ok, :crypto.hash(:sha256, token)}

  defp response_digest(_), do: {:error, :unauthorized}

  defp authenticate(token, tenant, options) do
    case ApiKeyAuthentication.authenticate(token, options) do
      {:ok, %Principal{tenant_key: ^tenant, scopes: scopes, api_key_id: key}} ->
        if MapSet.member?(scopes, :calls), do: {:ok, {:api, key}}, else: {:error, :forbidden}

      {:ok, _} ->
        {:error, :forbidden}

      {:error, :invalid_api_key} ->
        {:error, :unauthorized}

      _ ->
        {:error, :unavailable}
    end
  end

  defp variables(%{"variables" => values} = body) when map_size(body) == 1 and is_map(values),
    do: {:ok, values}

  defp variables(_), do: {:error, :invalid_patch}

  defp identifier(id) do
    if is_binary(id) and Regex.match?(@uuid, id), do: :ok, else: {:error, :not_found}
  end

  defp retry_key(key) do
    if is_binary(key) and Regex.match?(~r/\A[!-~]{1,256}\z/, key),
      do: :ok,
      else: {:error, :invalid_patch}
  end

  defp fetch_call(tenant, id, options) do
    with :ok <- identifier(id),
         {:ok, repo} <- Repositories.fetch(options, :call_repository),
         {:ok, %PreparedCall{tenant_key: ^tenant, id: ^id}} = found <-
           Repositories.call(repo, :fetch_call, [tenant, id]) do
      found
    else
      {:error, :not_found} -> {:error, :not_found}
      {:ok, _} -> {:error, :not_found}
      _ -> {:error, :unavailable}
    end
  end

  defp authorize_response(destination, target, plan) do
    key = target.participant_key
    id = target.participant_id

    case plan do
      %{
        participants: %{^key => %{participant_id: ^id}},
        data_requests: %{^key => %{destination: ^destination}}
      } ->
        :ok

      _ ->
        {:error, :not_found}
    end
  end

  defp authorize({:api, key}, call, options) do
    with {:ok, repo} <- Repositories.fetch(options, :variable_grant_repository),
         {:ok, scope} when is_map(scope) and map_size(scope) > 0 <-
           Repositories.call(repo, :fetch, [call.tenant_key, key, call.flow_id]) do
      {:ok, %{source: :api, principal_id: key, outputs: scope}}
    else
      {:ok, _} -> {:error, :forbidden}
      error -> error
    end
  end

  defp active(call) do
    status(
      call.state,
      not is_nil(call.hangup_requested_at) or not is_nil(call.ended_at),
      call.incarnation_binding_verified and is_binary(call.incarnation_id) and
        call.incarnation_id != "" and is_binary(call.room_id) and call.room_id != ""
    )
  end

  @doc false
  def status(_, true, _), do: {:error, :expired}
  def status(:running, false, true), do: :ok
  def status(state, _, _) when state in [:ended, :failed], do: {:error, :expired}
  def status(_, _, _), do: {:error, :unavailable}
end
