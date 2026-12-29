defmodule Vxpipe.Persistence.Test.DialerFixture do
  @moduledoc false
  alias Vxpipe.Calls.Dialer.{Draft, Scope}
  alias Vxpipe.Calls.PublicId
  alias Vxpipe.Persistence.Dialer.Store
  alias Vxpipe.Persistence.Repo

  def active(tenant, options \\ []) do
    now = Keyword.get_lazy(options, :now, &DateTime.utc_now/0)

    draft = %Draft{
      tenant_key: tenant,
      flow_id: "42",
      revision: Keyword.get(options, :revision, 3),
      user_id: PublicId.uuid(),
      session_id: PublicId.uuid(),
      source_digest: String.duplicate("a", 64),
      binding_digest: :crypto.hash(:sha256, "draft"),
      max_duration_ms: 60_000,
      caller_number: Keyword.get(options, :caller_number, "+1234567890")
    }

    scope =
      struct(
        Scope,
        Map.put(Map.from_struct(draft), :editor_digest, :crypto.strong_rand_bytes(32))
      )

    {:ok, prep} = Store.issue(Repo, scope, draft, now)
    {:ok, run, :new} = Store.reserve(Repo, scope, prep.id, Atom.to_string(node()), now)
    {:ok, active} = Store.activate(Repo, run, PublicId.uuid(), "rinc-" <> PublicId.uuid(), now)
    %{scope: scope, run: active, now: now}
  end
end
