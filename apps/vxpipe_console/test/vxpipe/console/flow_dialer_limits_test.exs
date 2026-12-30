defmodule Vxpipe.Console.FlowDialerLimitsTest do
  use ExUnit.Case, async: false
  import Vxpipe.Console.Test.FlowDialer

  alias Vxpipe.Calls.{Administration, ProviderCredentials, PublicId}
  alias Vxpipe.Calls.Dialer.{Control, Scope}
  alias Vxpipe.Gateway.Dialer

  alias Vxpipe.Persistence.{
    CredentialKeyring,
    IdentitySessionStore,
    ProviderCredentialStore,
    Repo
  }

  alias Vxpipe.Persistence.Schema.{DialerRun, IdentityMembership, Tenant}

  @moduletag capture_log: true

  setup do
    setup_editor()
  end

  test "the pinned plan inherits platform, application and tenant defaults in order", c do
    ctx = saved(c)
    application = [max_duration_ms: 900_000]

    other =
      Keyword.put(application, :tenants, %{PublicId.tenant_key() => [max_duration_ms: 160_000]})

    tenant = Keyword.put(application, :tenants, %{c.tenant => [max_duration_ms: 720_000]})

    for {settings, expected} <- [
          {[], 1_800_000},
          {application, 900_000},
          {other, 900_000},
          {tenant, 720_000}
        ] do
      assert_duration(ctx, settings, expected)
    end

    flow = saved(c, Map.put(source(), :limits, %{max_duration_ms: 86_400_000}))
    assert_duration(flow, tenant, 86_400_000)
  end

  test "a changed limit or expired login during permission cannot start the prepared call", c do
    ctx = saved(c)
    {:ok, pending} = Dialer.prepare(ctx.scope, ctx.options)
    other = Keyword.put(ctx.options, :call_duration, max_duration_ms: 50_000)
    assert {:error, :stale_bindings} = Dialer.start(ctx.scope, pending.id, other)
    assert Repo.get!(DialerRun, pending.id).run_id == nil
    :ok = IdentitySessionStore.revoke_one(ctx.digest, DateTime.utc_now())
    assert {:error, :forbidden} = Dialer.start(ctx.scope, pending.id, ctx.options)
    assert Repo.get!(DialerRun, pending.id).run_id == nil
  end

  test "a model credential withdrawn or rebound during permission cannot start the call", c do
    {:ok, ring} = CredentialKeyring.new("editor", %{"editor" => :crypto.strong_rand_bytes(32)})
    repo = {ProviderCredentialStore, [repo: Repo, keyring: ring]}
    options = Keyword.put(c.options, :provider_credential_repository, repo)

    provision = fn ->
      payload = %{"api_key" => Base.url_encode64(:crypto.strong_rand_bytes(32))}
      ProviderCredentials.provision(c.tenant, "google", "desk", "api_key", payload, options)
    end

    {:ok, original} = provision.()
    model = %{provider: "google", model: "gemini-2.5-flash", credential_name: "desk"}
    draft = put_in(source(), [:defaults, :capabilities, :llm], model)
    ctx = saved(%{c | options: options}, draft)
    assert {:ok, pending} = Dialer.prepare(ctx.scope, options)
    assert :ok = ProviderCredentials.delete(c.tenant, original.id, options)

    assert {:error, %{code: :provider_credential_unavailable}} =
             Dialer.start(ctx.scope, pending.id, options)

    assert Repo.get!(DialerRun, pending.id).run_id == nil
    {:ok, replacement} = provision.()
    refute replacement.id == original.id
    assert {:error, :stale_bindings} = Dialer.start(ctx.scope, pending.id, options)
    assert Repo.get!(DialerRun, pending.id).run_id == nil
    assert {:ok, _fresh} = Dialer.prepare(ctx.scope, options)
  end

  test "the same editor can test in another tenant and a coworker can test the same flow", c do
    one = saved(c)
    two = saved(%{c | tab: PublicId.uuid()}, %{source() | name: "Other desk"})
    refute one.scope.flow_id == two.scope.flow_id
    colleague = editor(c.tenant)
    {:ok, scope} = Scope.new(colleague.principal, c.tenant, one.scope.flow_id, 1, PublicId.uuid())
    second_user = %{one | scope: scope}
    second_tenant = add_tenant(one)
    %{run: first} = ready(one)
    {:ok, competing} = Dialer.prepare(two.scope, c.options)
    assert {:error, :preview_in_progress} = Dialer.start(two.scope, competing.id, c.options)
    %{run: concurrent} = ready(second_user)
    %{run: independent} = ready(second_tenant)

    for {ctx, run} <- [{one, first}, {second_user, concurrent}, {second_tenant, independent}] do
      assert {:ok, %{run: %{state: :active}}} = Dialer.status(ctx.scope, run.id, c.options)

      for other <- [first, concurrent, independent], other.id != run.id do
        assert {:error, :not_found} = Dialer.observe(ctx.scope, other.id, nil, c.options)
        assert {:error, :not_found} = Dialer.stop(ctx.scope, other.id, :hangup, c.options)
      end

      assert {:ok, _} = Dialer.stop(ctx.scope, run.id, :hangup, c.options)
      await(ctx, run.id, :ended)
    end

    assert {:error, :preview_in_progress} = Dialer.start(two.scope, competing.id, c.options)
    %{run: retry} = ready(two)
    {:ok, _} = Dialer.stop(two.scope, retry.id, :hangup, c.options)
    await(two, retry.id, :ended)
  end

  defp assert_duration(ctx, settings, expected) do
    opts = Keyword.put(ctx.options, :call_duration, settings)
    {:ok, pending} = Dialer.prepare(ctx.scope, opts)
    assert pending.draft.max_duration_ms == expected
    {:ok, run, :new} = Control.reserve(ctx.scope, pending.id, opts)
    assert {:ok, call} = Control.build(ctx.scope, run, opts)
    assert call.plan.max_duration_ms == expected
    assert DateTime.diff(run.expires_at, run.created_at, :microsecond) == 3_600_000_000
    assert {:ok, _} = Control.finish(run, :cancelled, opts)
  end

  defp add_tenant(ctx) do
    {:ok, next, _} = Administration.bootstrap_tenant("Other tenant", [:admin], ctx.options)
    tenant = Repo.get_by!(Tenant, key: next.key)

    Repo.insert!(
      IdentityMembership.changeset(%IdentityMembership{}, %{
        user_id: ctx.user.id,
        tenant_id: tenant.id,
        access_level: "read_write"
      })
    )

    {:ok, actor} = Control.current(ctx.scope, ctx.options)
    saved(%{ctx | tenant: next.key, principal: actor, tab: PublicId.uuid()})
  end
end
