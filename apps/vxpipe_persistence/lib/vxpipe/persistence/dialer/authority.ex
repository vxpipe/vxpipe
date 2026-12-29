defmodule Vxpipe.Persistence.Dialer.Authority do
  @moduledoc "Recheck the original browser session and its current flow grants without retaining a token."
  @behaviour Vxpipe.Calls.Dialer.Control

  import Ecto.Query

  alias Vxpipe.Identity.Principal
  alias Vxpipe.Persistence.IdentityRecord

  alias Vxpipe.Persistence.Schema.{
    AuthenticationInstallation,
    IdentityRole,
    IdentitySession,
    IdentityUser
  }

  @private [log: false, telemetry_event: nil]

  @impl true
  def current(repo, scope) do
    if repo.in_transaction?() do
      resolve(repo, scope)
    else
      case repo.transaction(fn -> resolve(repo, scope) end, @private) do
        {:ok, result} -> result
        error -> error
      end
    end
  end

  defp resolve(repo, scope) do
    with {user, role, expires} <- repo.one(lookup(scope), @private),
         memberships = IdentityRecord.load_memberships(user.id),
         actor = IdentityRecord.user_port_map(%{user | role: role}, memberships),
         grants = IdentityRecord.role_port_map(role),
         {:ok, principal} <-
           Principal.for_session(actor, grants, %{public_id: scope.session_id}),
         true <- DateTime.before?(DateTime.utc_now(), expires) do
      {:ok, principal}
    else
      _ -> {:error, :forbidden}
    end
  end

  defp lookup(scope) do
    from(s in IdentitySession,
      join: u in IdentityUser,
      on: u.id == s.user_id,
      join: r in IdentityRole,
      on: r.id == u.role_id,
      join: i in AuthenticationInstallation,
      on: i.key == "default",
      where:
        s.public_id == ^scope.session_id and u.public_id == ^scope.user_id and
          is_nil(u.disabled_at) and is_nil(s.revoked_at) and
          not is_nil(i.setup_completed_at) and not is_nil(i.initial_superadmin_user_id),
      lock: "FOR SHARE",
      select: {u, r, s.expires_at}
    )
  end
end
