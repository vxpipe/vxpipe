defmodule Vxpipe.Persistence.Dialer.AuthorityTest do
  use Vxpipe.Persistence.DataCase, async: false

  alias Vxpipe.Calls.Dialer.{Control, Scope}
  alias Vxpipe.Calls.{Administration, Flows, PublicId}
  alias Vxpipe.Persistence.{CredentialStore, FlowStore}
  alias Vxpipe.Persistence.{Dialer.Authority, Dialer.Store, OAuthFixtures}
  alias Vxpipe.Persistence.Schema.{IdentityRole, IdentitySession}

  setup do
    %{user: user, principal: principal} = OAuthFixtures.browser_user()
    tenant = PublicId.tenant_key()
    {:ok, scope} = Scope.new(principal, tenant, "42", 1, PublicId.uuid())
    options = [dialer_authority: {Authority, Repo}, dialer_repository: {Store, Repo}]
    session = Repo.get_by!(IdentitySession, public_id: scope.session_id)
    %{user: user, scope: scope, session: session, options: options, principal: principal}
  end

  test "a policy change during microphone permission cannot reserve an unchanged revision", ctx do
    {scope, _, options} = saved(ctx)
    disable_writes()
    assert {:ok, ready} = Control.prepare(scope, options)
    Application.put_env(:vxpipe_call_engine, :write_caller_transcript_sources, true)

    assert {:error, :stale_bindings} = Control.reserve(scope, ready.id, options)
    assert {:ok, %{run_id: nil, state: :prepared}} = Control.fetch(scope, ready.id, options)
    assert {:ok, fresh} = Control.prepare(scope, options)
    assert {:ok, run, :new} = Control.reserve(scope, fresh.id, options)
    assert {:ok, call} = Control.build(scope, run, options)
    assert call.plan.transcript_policy == :selected
    assert is_nil(call.flow_publication_version)
  end

  test "policy replacement during compilation invalidates a prepared run before media", ctx do
    {scope, _, options} = saved(ctx)
    disable_writes()
    assert {:ok, ready} = Control.prepare(scope, options)
    assert {:ok, run, :new} = Control.reserve(scope, ready.id, options)

    racing =
      Keyword.put(options, :actor_id_generator, fn ->
        Application.put_env(:vxpipe_call_engine, :write_caller_transcript_sources, true)
        PublicId.uuid()
      end)

    assert {:error, :stale_bindings} = Control.build(scope, run, racing)
    assert {:ok, ^run, :existing} = Control.reserve(scope, ready.id, options)

    assert {:error, :stale_bindings} =
             Control.activate(scope, run, "room", "incarnation", options)
  end

  test "a session revoked while compiling cannot finish a private admission", ctx do
    {scope, _, options} = saved(ctx)
    assert {:ok, ready} = Control.prepare(scope, options)
    assert {:ok, run, :new} = Control.reserve(scope, ready.id, options)

    racing =
      Keyword.put(options, :actor_id_generator, fn ->
        Repo.update!(Ecto.Changeset.change(ctx.session, revoked_at: DateTime.utc_now()))
        PublicId.uuid()
      end)

    assert {:error, :forbidden} = Control.build(scope, run, racing)
    assert {:error, :forbidden} = Control.activate(scope, run, "room", "incarnation", options)
    assert {:ok, %{state: :stopping}} = Control.withdraw(scope, run.id, :revoked, options)
  end

  defp disable_writes do
    previous = Application.fetch_env(:vxpipe_call_engine, :write_caller_transcript_sources)

    on_exit(fn ->
      case previous do
        {:ok, value} ->
          Application.put_env(:vxpipe_call_engine, :write_caller_transcript_sources, value)

        :error ->
          Application.delete_env(:vxpipe_call_engine, :write_caller_transcript_sources)
      end
    end)

    Application.put_env(:vxpipe_call_engine, :write_caller_transcript_sources, false)
  end

  for stage <- [:prepare, :reserve, :activate] do
    test "revocation during #{stage} does not authorize the newly prepared result", ctx do
      {scope, _, options} = saved(ctx)

      racing =
        Keyword.put(options, :actor_id_generator, fn ->
          Repo.update!(Ecto.Changeset.change(ctx.session, revoked_at: DateTime.utc_now()))
          PublicId.uuid()
        end)

      result =
        case unquote(stage) do
          :prepare ->
            Control.prepare(scope, racing)

          :reserve ->
            assert {:ok, ready} = Control.prepare(scope, options)
            Control.reserve(scope, ready.id, racing)

          :activate ->
            assert {:ok, ready} = Control.prepare(scope, options)
            assert {:ok, run, :new} = Control.reserve(scope, ready.id, options)
            Control.activate(scope, run, "room", "incarnation", racing)
        end

      assert {:error, :forbidden} = result
    end
  end

  test "a save during the final session check prevents activation", ctx do
    {scope, source, options} = saved(ctx)
    assert {:ok, ready} = Control.prepare(scope, options)
    assert {:ok, run, :new} = Control.reserve(scope, ready.id, options)

    ref = make_ref()

    recheck = fn ->
      receive do
        {:compiling, ^ref} ->
          assert {:ok, %{revision: 2}} =
                   Flows.save(
                     scope.tenant_key,
                     source,
                     Keyword.put(options, :flow_id, scope.flow_id)
                   )

          send(self(), {:saved, ref})
      after
        0 -> :ok
      end
    end

    racing =
      Keyword.merge(options,
        actor_id_generator: fn ->
          send(self(), {:compiling, ref})
          PublicId.uuid()
        end,
        dialer_authority: {__MODULE__, recheck}
      )

    assert {:error, :stale_revision} = Control.activate(scope, run, "room", "incarnation", racing)
    assert_received {:saved, ^ref}
    assert {:ok, %{state: :starting}} = Control.fetch(scope, run.id, options)
  end

  def current(recheck, scope) do
    recheck.()
    Authority.current(Repo, scope)
  end

  test "an owner resolves current authority from the original session without its token", ctx do
    assert {:ok, principal} = Control.current(ctx.scope, ctx.options)
    assert principal == ctx.principal
    other = OAuthFixtures.browser_user()

    for scope <- [
          %{ctx.scope | session_id: other.principal.session_public_id},
          %{ctx.scope | user_id: other.principal.user_public_id}
        ] do
      assert {:error, :forbidden} = Control.current(scope, ctx.options)
    end
  end

  test "access follows role grants and memberships, even before a revocation notice", ctx do
    role =
      Repo.insert!(
        IdentityRole.ordinary_changeset(%IdentityRole{}, %{
          public_id: PublicId.uuid(),
          name: "Reader",
          slug: "reader-#{PublicId.uuid()}"
        })
      )

    Repo.update!(Ecto.Changeset.change(ctx.user, role_id: role.id))
    assert {:error, :forbidden} = Control.current(ctx.scope, ctx.options)
  end

  test "an expired or disabled browser session loses control", ctx do
    Repo.update!(Ecto.Changeset.change(ctx.user, disabled_at: DateTime.utc_now()))
    assert {:error, :forbidden} = Control.current(ctx.scope, ctx.options)
    Repo.update!(Ecto.Changeset.change(Repo.reload!(ctx.user), disabled_at: nil))

    Repo.update!(
      Ecto.Changeset.change(ctx.session, expires_at: DateTime.add(DateTime.utc_now(), -1))
    )

    assert {:error, :forbidden} = Control.current(ctx.scope, ctx.options)
  end

  test "an unpublished flow is checked before reservation and gets a single immutable identity",
       ctx do
    {scope, source, options} = saved(ctx)
    assert {:ok, ready} = Control.prepare(scope, options)
    assert ready.state == :prepared
    assert ready.run_id == nil
    assert {:ok, run, :new} = Control.reserve(scope, ready.id, options)
    assert {:ok, call} = Control.build(scope, run, options)
    assert call.id == run.run_id
    assert call.plan.call_id == run.run_id
    assert call.plan.origin == :flow_editor_dialer
    assert run.owner == Atom.to_string(node())

    assert {:ok, _} =
             Flows.save(scope.tenant_key, source, Keyword.put(options, :flow_id, scope.flow_id))

    assert {:ok, ^run, :existing} = Control.reserve(scope, ready.id, options)
    assert {:error, :stale_revision} = Control.build(scope, run, options)
    assert {:ok, %{state: :stopping}} = Control.stop(scope, ready.id, :cancelled, options)
    assert {:error, :cancelled} = Control.build(scope, run, options)
    assert {:error, :cancelled} = Control.activate(scope, run, "x", "y", options)
  end

  test "a draft superseded during permission cannot take the slot", ctx do
    {scope, source, options} = saved(ctx)
    assert {:ok, ready} = Control.prepare(scope, options)

    assert {:ok, _} =
             Flows.save(scope.tenant_key, source, Keyword.put(options, :flow_id, scope.flow_id))

    assert {:error, :stale_revision} = Control.reserve(scope, ready.id, options)
    assert {:ok, %{run_id: nil}} = Control.fetch(scope, ready.id, options)
    assert {:ok, second} = Control.prepare(%{scope | revision: 2}, options)
    assert {:ok, _, :new} = Control.reserve(%{scope | revision: 2}, second.id, options)
  end

  test "revocation closes even the same tab, leaving the server free to finish cleanup", ctx do
    {scope, _, options} = saved(ctx)
    assert {:ok, ready} = Control.prepare(scope, options)
    assert {:ok, run, :new} = Control.reserve(scope, ready.id, options)
    assert {:ok, ^run} = Control.fetch(scope, run.id, options)

    other_tab = %{scope | editor_digest: :crypto.strong_rand_bytes(32)}
    assert {:error, :not_found} = Control.fetch(other_tab, run.id, options)
    assert {:error, :not_found} = Control.renew(other_tab, run.id, options)
    assert {:error, :not_found} = Control.stop(other_tab, run.id, :hangup, options)
    assert {:ok, active} = Control.activate(scope, run, "room", "incarnation", options)
    assert active.state == :active
    assert {:ok, _} = Control.renew(scope, run.id, options)

    Repo.update!(Ecto.Changeset.change(ctx.session, revoked_at: DateTime.utc_now()))
    assert {:error, :forbidden} = Control.fetch(scope, run.id, options)
    assert {:error, :forbidden} = Control.renew(scope, run.id, options)
    assert {:error, :forbidden} = Control.reserve(scope, run.id, options)
    assert {:error, :forbidden} = Control.stop(scope, run.id, :hangup, options)
    assert {:ok, %{state: :stopping}} = Control.withdraw(scope, run.id, :revoked, options)
    assert {:ok, %{state: :ended, reason: :revoked}} = Control.finish(run, :revoked, options)
  end

  defp saved(ctx) do
    options =
      ctx.options ++
        [
          credential_repository: {CredentialStore, Repo},
          flow_repository: {FlowStore, Repo},
          registries: %{host_tools: %{}}
        ]

    {:ok, tenant, _} = Administration.bootstrap_tenant("Editor", [:admin], options)

    source = %{
      schema_version: Vxpipe.CallEngine.Flow.schema_version(),
      name: "Test desk",
      incoming_call: %{caller: "visitor", handled_by: "agent"},
      defaults: %{
        model_type: "llm",
        capabilities: %{
          speech_to_text: %{provider: "morse_code", model: "morse"},
          llm: %{provider: "fixture", model: "test"},
          text_to_speech: %{provider: "morse_code", model: "morse"}
        }
      },
      participants: %{
        "visitor" => %{
          type: "human",
          connection: %{service: "web", mode: "receive", admission: "start_call"}
        },
        "agent" => %{type: "agent", prompt: "Help the caller."}
      }
    }

    {:ok, saved} = Flows.save(tenant.key, source, options)
    {:ok, scope} = Scope.new(ctx.principal, tenant.key, saved.flow_id, 1, PublicId.uuid())
    {scope, source, options}
  end
end
