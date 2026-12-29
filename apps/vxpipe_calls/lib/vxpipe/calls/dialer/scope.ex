defmodule Vxpipe.Calls.Dialer.Scope do
  @moduledoc "The authorized editor instance. Only a digest of its ephemeral secret reaches storage."
  alias Vxpipe.Calls.Dialer.Draft

  @enforce_keys [:tenant_key, :flow_id, :revision, :user_id, :session_id, :editor_digest]
  @derive {Inspect, only: [:tenant_key, :flow_id, :revision]}
  defstruct @enforce_keys

  def new(actor, tenant, flow_id, revision, editor) do
    with :ok <- Draft.authorize(actor, tenant),
         do: for_cleanup(actor, tenant, flow_id, revision, editor)
  end

  @doc "Reconstruct an exact editor binding to withdraw access after its write grant is gone."
  def for_cleanup(
        %Vxpipe.Identity.Principal{credential_kind: :browser_session} = actor,
        tenant,
        flow_id,
        revision,
        editor
      )
      when is_binary(actor.session_public_id) and is_binary(actor.user_public_id) and
             is_binary(editor) and byte_size(editor) in 32..128 and
             is_binary(flow_id) and byte_size(flow_id) in 1..19 and
             is_integer(revision) and revision in 1..2_147_483_647 do
    if Regex.match?(~r/\A[1-9][0-9]*\z/, flow_id) do
      {:ok,
       %__MODULE__{
         tenant_key: tenant,
         flow_id: flow_id,
         revision: revision,
         user_id: actor.user_public_id,
         session_id: actor.session_public_id,
         editor_digest: :crypto.hash(:sha256, editor)
       }}
    else
      {:error, :invalid_request}
    end
  end

  def for_cleanup(_, _, _, _, _), do: {:error, :invalid_request}

  def matches?(%__MODULE__{} = scope, %Draft{} = draft) do
    scope.tenant_key == draft.tenant_key and scope.flow_id == draft.flow_id and
      scope.revision == draft.revision and scope.user_id == draft.user_id and
      scope.session_id == draft.session_id
  end
end
