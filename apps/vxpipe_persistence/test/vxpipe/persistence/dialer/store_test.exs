defmodule Vxpipe.Persistence.Dialer.StoreTest do
  use Vxpipe.Persistence.DataCase, async: true

  alias Vxpipe.Calls.Dialer.{Draft, Scope}
  alias Vxpipe.Calls.PublicId
  alias Vxpipe.Persistence.Dialer.Store
  alias Vxpipe.Persistence.Schema.{Call, DialerRun}

  @now ~U[2026-12-29 12:00:00.000000Z]
  setup do
    draft = %Draft{
      tenant_key: PublicId.tenant_key(),
      flow_id: "42",
      revision: 3,
      user_id: PublicId.uuid(),
      session_id: PublicId.uuid(),
      source_digest: String.duplicate("a", 64),
      binding_digest: :crypto.hash(:sha256, "pinned"),
      max_duration_ms: 86_400_000,
      caller_number: "+1234567890"
    }

    %{draft: draft, scope: editor(draft)}
  end

  test "an issued, unexpired attempt has one start, one fixed deadline and no ordinary call",
       ctx do
    %{draft: draft, scope: scope} = ctx
    assert {:ok, ready} = Store.issue(Repo, scope, draft, @now)
    assert ready.state == :prepared
    assert ready.run_id == nil
    assert ready.prepared_until == at(90)
    assert {:ok, run, :new} = Store.reserve(Repo, scope, ready.id, "node-a", at(80))
    assert run.draft == draft
    assert run.run_id != ready.id
    assert run.state == :starting
    assert run.created_at == at(80)
    assert run.expires_at == at(3680)
    assert run.lease_until == at(125)
    assert {:ok, ^run, :existing} = Store.reserve(Repo, scope, ready.id, "node-b", at(95))
    assert {:ok, ^run} = Store.fetch(Repo, scope, ready.id, at(95))
    refute Repo.get_by(Call, public_id: run.run_id)
    assert {:ok, active} = Store.activate(Repo, run, "room", "incarnation", at(96))
    assert active.state == :active
    assert active.incarnation_id == "incarnation"
    assert {:ok, renewed} = Store.renew(Repo, scope, ready.id, at(110))
    assert renewed.lease_until == at(155)
    assert renewed.expires_at == run.expires_at
    assert {:error, :lease_expired} = Store.renew(Repo, scope, ready.id, at(155))
    assert {:ok, stopping} = Store.stop(Repo, scope, ready.id, :hangup, at(156))
    assert stopping.state == :stopping
    assert {:ok, ended} = Store.finish(Repo, run, :media_failed, at(157))
    assert ended.reason == :hangup
    assert ended.state == :ended
    assert {:ok, ^ended} = Store.stop(Repo, scope, ready.id, :cancelled, at(159))
    assert {:ok, ^ended, :existing} = Store.reserve(Repo, scope, ready.id, "another", at(200))
    assert {:ok, ^ended} = Store.fetch(Repo, scope, ready.id, at(3679))
    assert {:error, :not_found} = Store.fetch(Repo, scope, ready.id, at(3680))
    assert {:error, :not_found} = Store.reserve(Repo, scope, ready.id, "node-b", at(3681))
    refute Repo.get_by(Call, public_id: run.run_id)
  end

  test "a second tab, session, user, tenant or revision cannot read, reserve, renew or cancel",
       ctx do
    {:ok, issued} = Store.issue(Repo, ctx.scope, ctx.draft, @now)

    for wrong <- [
          editor(ctx.draft),
          %{ctx.scope | session_id: PublicId.uuid()},
          %{ctx.scope | user_id: PublicId.uuid()},
          %{ctx.scope | tenant_key: PublicId.tenant_key()},
          %{ctx.scope | flow_id: "43"},
          %{ctx.scope | revision: 4}
        ] do
      assert {:error, :not_found} = Store.fetch(Repo, wrong, issued.id, @now)
      assert {:error, :not_found} = Store.reserve(Repo, wrong, issued.id, "node", @now)
      assert {:error, :not_found} = Store.renew(Repo, wrong, issued.id, @now)
      assert {:error, :not_found} = Store.stop(Repo, wrong, issued.id, :cancelled, @now)
    end

    assert {:ok, _, :new} = Store.reserve(Repo, ctx.scope, issued.id, "node", @now)
  end

  test "cancel before start wins and an expired or purged preparation cannot create a call",
       ctx do
    {:ok, issued} = Store.issue(Repo, ctx.scope, ctx.draft, @now)
    assert {:ok, cancelled} = Store.stop(Repo, ctx.scope, issued.id, :cancelled, at(1))
    assert cancelled.state == :ended
    assert cancelled.run_id == nil
    assert {:ok, ^cancelled, :existing} = Store.reserve(Repo, ctx.scope, issued.id, "node", at(2))
    {:ok, unused} = Store.issue(Repo, ctx.scope, ctx.draft, @now)
    assert {:error, :not_found} = Store.reserve(Repo, ctx.scope, unused.id, "node", at(90))
    assert {:ok, 2} = Store.purge(Repo, at(90), 10)
    assert {:error, :not_found} = Store.reserve(Repo, ctx.scope, issued.id, "node", at(91))
    assert Repo.aggregate(DialerRun, :count) == 0
  end

  test "the tenant and user slot stays reserved until cleanup, including during cancellation",
       ctx do
    {:ok, first} = Store.issue(Repo, ctx.scope, ctx.draft, @now)
    {:ok, run, :new} = Store.reserve(Repo, ctx.scope, first.id, "node-a", @now)
    changed = %{ctx.draft | flow_id: "53", session_id: PublicId.uuid()}
    other = editor(changed)
    {:ok, second} = Store.issue(Repo, other, changed, @now)
    assert {:error, :preview_in_progress} = Store.reserve(Repo, other, second.id, "node-b", at(1))

    for independent <- [
          %{ctx.draft | tenant_key: PublicId.tenant_key()},
          %{ctx.draft | user_id: PublicId.uuid()}
        ] do
      scope = editor(independent)
      {:ok, prep} = Store.issue(Repo, scope, independent, @now)
      assert {:ok, _, :new} = Store.reserve(Repo, scope, prep.id, "node-a", @now)
    end

    {:ok, _} = Store.stop(Repo, ctx.scope, first.id, :cancelled, at(2))
    assert {:error, :cancelled} = Store.activate(Repo, run, "room", "inc", at(2))
    {:ok, competing} = Store.issue(Repo, other, changed, at(3))

    assert {:error, :preview_in_progress} =
             Store.reserve(Repo, other, competing.id, "node-b", at(3))

    assert {:error, :not_found} =
             Store.finish(Repo, %{run | run_id: PublicId.uuid()}, :hangup, at(4))

    assert {:ok, _} = Store.finish(Repo, run, :cancelled, at(5))
    assert {:error, :preview_in_progress} = Store.reserve(Repo, other, second.id, "node-b", at(6))
    {:ok, fresh} = Store.issue(Repo, other, changed, at(6))
    assert {:ok, _, :new} = Store.reserve(Repo, other, fresh.id, "node-b", at(6))
  end

  test "bounded cleanup catches expired leases separately and removes active rooms at the exact cutoff",
       ctx do
    {:ok, prep} = Store.issue(Repo, ctx.scope, ctx.draft, @now)
    {:ok, run, :new} = Store.reserve(Repo, ctx.scope, prep.id, "owner", @now)
    {:ok, active} = Store.activate(Repo, run, "room", "inc", @now)
    assert {:ok, []} = Store.abandoned(Repo, at(44), 5)
    assert {:ok, [^active]} = Store.abandoned(Repo, at(45), 5)
    assert {:ok, 0} = Store.purge(Repo, at(3599), 1)
    {:ok, later} = Store.issue(Repo, ctx.scope, ctx.draft, at(3599))
    assert {:ok, 1} = Store.purge(Repo, at(3600), 1)
    assert {:ok, 0} = Store.purge(Repo, at(3600), 1)
    refute Repo.get(DialerRun, prep.id)
    assert {:error, :not_found} = Store.finish(Repo, active, :hangup, at(3601))
    assert {:error, :not_found} = Store.reserve(Repo, ctx.scope, prep.id, "node", at(3601))
    assert {:ok, _, :new} = Store.reserve(Repo, ctx.scope, later.id, "owner", at(3601))
  end

  test "expiry while waiting for an attempt lock or a competing slot still fences admission",
       ctx do
    for times <- [[0, 90], [0, 89, 90]] do
      {:ok, ready} = Store.issue(Repo, ctx.scope, ctx.draft, @now)

      assert {:error, :not_found} =
               Store.reserve(Repo, ctx.scope, ready.id, "node-a", clock(times))

      assert Repo.get!(DialerRun, ready.id).state == :prepared
    end

    {:ok, ready} = Store.issue(Repo, ctx.scope, ctx.draft, @now)
    {:ok, _, :new} = Store.reserve(Repo, ctx.scope, ready.id, "node-a", @now)
    assert {:error, :lease_expired} = Store.renew(Repo, ctx.scope, ready.id, clock([44, 45]))
    assert {:error, :not_found} = Store.fetch(Repo, ctx.scope, ready.id, clock([3599, 3600]))
  end

  test "a hangup crossing the cutoff cannot extend or recreate a run", ctx do
    {:ok, ready} = Store.issue(Repo, ctx.scope, ctx.draft, @now)
    {:ok, run, :new} = Store.reserve(Repo, ctx.scope, ready.id, "owner", @now)
    {:ok, active} = Store.activate(Repo, run, "room", "inc", @now)

    # First the stop crosses the cutoff while acquiring the row lock.
    assert {:error, :not_found} =
             Store.stop(Repo, ctx.scope, ready.id, :hangup, clock([3599, 3600]))

    assert Repo.get!(DialerRun, ready.id).state == :active

    # In the opposite order, hangup wins but teardown is still pending.
    assert {:ok, %{state: :stopping, reason: :hangup}} =
             Store.stop(Repo, ctx.scope, ready.id, :hangup, at(3599))

    assert {:error, :not_found} = Store.finish(Repo, active, :disconnected, clock([3599, 3600]))
    assert {:ok, 1} = Store.purge(Repo, at(3600), 1)
    assert {:error, :not_found} = Store.stop(Repo, ctx.scope, ready.id, :hangup, at(3600))
    assert {:error, :not_found} = Store.finish(Repo, active, :disconnected, at(3601))
    refute Repo.get(DialerRun, ready.id)
  end

  test "only an active owner can replace earlier reviews for its own editor across revisions",
       ctx do
    finish = fn scope ->
      {:ok, ready} = Store.issue(Repo, scope, ctx.draft, @now)
      {:ok, run, :new} = Store.reserve(Repo, scope, ready.id, "node-a", @now)
      {:ok, ended} = Store.finish(Repo, run, :hangup, @now)
      ended
    end

    other = editor(ctx.draft)
    separate = finish.(other)
    first = finish.(ctx.scope)
    current = %{ctx.scope | revision: 4}
    {:ok, next} = Store.issue(Repo, current, %{ctx.draft | revision: 4}, @now)
    {:ok, run, :new} = Store.reserve(Repo, current, next.id, "node-b", @now)
    assert {:error, :cancelled} = Store.replace_reviews(Repo, current, run, @now)
    {:ok, run} = Store.activate(Repo, run, "room", "incarnation", @now)
    assert {:error, :cancelled} = Store.replace_reviews(Repo, current, run, at(45))

    assert {:error, :not_found} =
             Store.replace_reviews(Repo, current, %{run | owner: "node-a"}, @now)

    assert {:error, :not_found} =
             Store.replace_reviews(
               Repo,
               %{current | editor_digest: other.editor_digest},
               run,
               @now
             )

    assert {:ok, ^first} = Store.fetch(Repo, ctx.scope, first.id, @now)
    assert {:ok, [^first]} = Store.replace_reviews(Repo, current, run, @now)
    assert {:ok, []} = Store.replace_reviews(Repo, current, run, @now)
    assert {:error, :not_found} = Store.fetch(Repo, ctx.scope, first.id, @now)
    assert {:ok, ^first, :existing} = Store.reserve(Repo, ctx.scope, first.id, "node-c", @now)
    assert {:ok, ^separate} = Store.fetch(Repo, other, separate.id, @now)
    assert {:ok, %{media_confirmed: true}} = Store.fetch(Repo, current, run.id, @now)
    assert {:ok, %{media_confirmed: true}} = Store.stop(Repo, current, run.id, :cancelled, @now)
    assert {:ok, %{media_confirmed: true}} = Store.finish(Repo, run, :remote_ended, @now)
    assert {:ok, %{media_confirmed: true}} = Store.fetch(Repo, current, run.id, @now)
    assert %{media_confirmed: false} = first
  end

  defp clock(offsets) do
    state = start_supervised!({Agent, fn -> offsets end}, id: make_ref())
    fn -> Agent.get_and_update(state, fn [one | rest] -> {at(one), rest} end) end
  end

  defp at(seconds), do: DateTime.add(@now, seconds, :second)

  defp editor(draft) do
    actor = %Vxpipe.Identity.Principal{
      user_public_id: draft.user_id,
      session_public_id: draft.session_id,
      account_kind: :member,
      grants: MapSet.new(["flows.write"]),
      assigned_tenants: %{draft.tenant_key => :read_write}
    }

    {:ok, scope} =
      Scope.new(actor, draft.tenant_key, draft.flow_id, draft.revision, PublicId.uuid())

    scope
  end
end
