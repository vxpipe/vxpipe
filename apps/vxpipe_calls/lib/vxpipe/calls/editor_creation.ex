defmodule Vxpipe.Calls.EditorCreation do
  @moduledoc """
  Reconcile the first save when the editor has no flow ID and the response
  was lost. The author and request have already passed write authorization.
  Never match by name or by the server-assigned IDs in the stored revision.
  """
  alias Vxpipe.Calls.{Flows, Repositories}
  alias Vxpipe.Identity.Principal

  @uuid ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/

  def save(actor, tenant, source, options) do
    case Keyword.pop(options, :editor_creation_id) do
      {nil, options} -> Flows.save(tenant, source, options)
      {id, options} -> create(actor, tenant, source, options, id)
    end
  end

  defp create(
         %Principal{credential_kind: :browser_session, user_public_id: user},
         tenant,
         source,
         options,
         id
       )
       when is_binary(user) and is_binary(id) do
    with true <- eligible?(Regex.match?(@uuid, id), Keyword.has_key?(options, :flow_id)),
         {:ok, repo} <- Repositories.fetch(options, :flow_repository) do
      key = digest({tenant, user, id})

      metadata =
        Keyword.take(options, [:base_revision, :participant_renames, :prompt_mentions_version])

      reconcile(repo, tenant, source, options, {key, digest({source, Map.new(metadata)})})
    else
      false -> {:error, :invalid_request}
      error -> error
    end
  end

  defp create(_, _, _, _, _), do: {:error, :invalid_request}

  @doc false
  def eligible?(valid, existing), do: valid and not existing

  defp reconcile(repo, tenant, source, options, receipt) do
    lookup = fn -> Repositories.call(repo, :created_revision, [tenant, receipt]) end

    case lookup.() do
      {:error, :not_found} ->
        case Flows.save(tenant, source, Keyword.put(options, :editor_creation, receipt)) do
          {:error, :creation_exists} -> lookup.()
          result -> result
        end

      result ->
        result
    end
  end

  defp digest(input), do: :crypto.hash(:sha256, :erlang.term_to_binary(input, [:deterministic]))
end
