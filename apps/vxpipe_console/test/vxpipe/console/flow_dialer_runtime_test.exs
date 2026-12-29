defmodule Vxpipe.Console.FlowDialerRuntimeTest do
  use ExUnit.Case, async: false
  import Vxpipe.Console.Test.FlowDialer

  alias Vxpipe.CallEngine
  alias Vxpipe.CallEngine.{OpeningAudio.AssetCache, TestOpeningAudioFetcher}
  alias Vxpipe.Calls.Dialer.Control
  alias Vxpipe.Gateway.Dialer
  alias Vxpipe.Persistence.{Dialer.Store, IdentitySessionStore, Repo}
  alias Vxpipe.Persistence.Schema.{Call, DialerRun}

  @moduletag capture_log: true
  setup do
    setup_editor()
  end

  test "an editor who cannot read Calls starts once and releases the slot after teardown", c do
    ctx = saved(c)
    %{scope: scope, options: opts} = ctx
    refute MapSet.member?(ctx.principal.grants, "calls.read")
    %{run: run, activation_id: nil} = ready(ctx)
    assert run.state == :active
    assert run.incarnation_id
    refute Repo.get_by(Call, public_id: run.run_id)
    assert {:error, :call_not_live} = CallEngine.inspect_live_call(ctx.tenant, run.run_id)
    assert {:ok, ^run} = Dialer.start(scope, run.id, opts)
    assert {:ok, renewed} = Dialer.renew(scope, run.id, opts)
    assert renewed.expires_at == run.expires_at
    assert {:ok, %{run: ^renewed}} = Dialer.status(scope, run.id, opts)
    assert DateTime.compare(renewed.lease_until, run.lease_until) != :lt

    other = %{scope | editor_digest: :crypto.strong_rand_bytes(32)}
    assert {:error, :not_found} = Dialer.status(other, run.id, opts)
    assert {:error, :not_found} = Dialer.stop(other, run.id, :hangup, opts)
    assert {:ok, competing} = Dialer.prepare(other, opts)
    assert {:error, :preview_in_progress} = Dialer.start(other, competing.id, opts)

    assert {:ok, monitor} =
             CallEngine.monitor_room_completion(ctx.tenant, run.room_id, run.incarnation_id)

    assert {:ok, _} = Dialer.stop(scope, run.id, :hangup, opts)
    assert_receive {:DOWN, ^monitor, :process, _, _}, 3_000
    %{run: ended} = await(ctx, run.id, :ended)
    assert ended.reason == :hangup
    assert {:ok, ^ended} = Dialer.start(scope, run.id, opts)
    assert {:ok, ^ended} = Dialer.stop(scope, run.id, :cancelled, opts)
    assert {:error, :preview_in_progress} = Dialer.start(other, competing.id, opts)
    refute Repo.get_by(Call, public_id: run.run_id)
    %{run: second} = ready(ctx)
    refute run.run_id == second.run_id
    assert {:ok, _} = Dialer.stop(scope, second.id, :hangup, opts)
    await(ctx, second.id, :ended)
  end

  test "cancel before permission or before a lost start reply cannot open a room", c do
    parent = self()

    fetch = fn ->
      send(parent, {:fetching, self()})

      receive do
        :resume -> {:error, :unavailable}
      end
    end

    cache = start_supervised!({AssetCache, maximum_entries: 8, maximum_bytes: 8_388_608})
    fetcher = {TestOpeningAudioFetcher, [observer: parent, response: fetch]}
    opts = Keyword.put(c.options, :wait_sound_settings, cache: cache, fetcher: fetcher)

    ctx =
      saved(
        %{c | options: opts},
        put_in(source(), [:wait_sounds, :call_setup], "https://example.invalid/blocked.wav")
      )

    scope = ctx.scope
    {:ok, first} = Dialer.prepare(scope, opts)
    assert {:ok, %{reason: :cancelled}} = Dialer.stop(scope, first.id, :cancelled, opts)
    assert {:ok, %{run_id: nil, reason: :cancelled}} = Dialer.start(scope, first.id, opts)
    {:ok, second} = Dialer.prepare(scope, opts)
    refute_received {:test_opening_audio_fetch, _, _}
    assert {:ok, run} = Dialer.start(scope, second.id, opts)
    track(run)
    assert_receive {:fetching, task}, 2_000
    assert {:ok, ^run} = Dialer.start(scope, second.id, opts)
    assert {:ok, _} = Dialer.stop(scope, second.id, :cancelled, opts)
    send(task, :resume)
    assert %{run: %{reason: :cancelled, room_id: nil}} = await(ctx, second.id, :ended)
    refute_received {:fetching, _}
  end

  test "loss of original login ends an attached room without any browser request", c do
    ctx = saved(c)
    %{run: run} = ready(ctx)

    assert {:ok, monitor} =
             CallEngine.monitor_room_completion(ctx.tenant, run.room_id, run.incarnation_id)

    :ok = IdentitySessionStore.revoke_one(c.digest, DateTime.utc_now())
    assert_receive {:DOWN, ^monitor, :process, _, _}, 3_000
    assert {:error, :forbidden} = Dialer.status(ctx.scope, run.id, c.options)
    assert %{state: :ended, reason: :revoked} = ended(ctx, run)
  end

  test "a lease cannot be revived by refreshing the screen or by a second owner", c do
    ctx = saved(c)
    %{run: run} = ready(ctx)
    expire_lease(run)
    assert {:error, :lease_expired} = Dialer.renew(ctx.scope, run.id, c.options)
    assert %{state: :ended, reason: :abandoned} = ended(ctx, run)
    assert {:ok, %{state: :ended}} = Dialer.start(ctx.scope, run.id, c.options)
  end

  test "no negotiated peer is terminal at the setup deadline and the next attempt is independent",
       c do
    ctx = saved(%{c | options: Keyword.put(c.options, :dialer_offer_timeout_ms, 400)})
    %{run: run} = ready(ctx)
    assert %{state: :ended, reason: :connection_timeout} = ended(ctx, run)
    assert {:error, :lease_expired} = Control.renew(ctx.scope, run.id, c.options)
  end

  test "the ordinary duration limit remains authoritative before negotiation", c do
    ctx = saved(c, Map.put(source(), :limits, %{max_duration_ms: 1_000}))
    %{run: run} = ready(ctx)
    assert %{state: :ended, reason: :limit} = ended(ctx, run)
  end

  test "ordinary remote termination wins over the session going down with the room", c do
    ctx = saved(c)
    %{run: run} = ready(ctx)
    :ok = CallEngine.end_call(run.draft.tenant_key, run.room_id, run.incarnation_id)
    assert %{state: :ended, reason: :remote_ended} = ended(ctx, run)
  end

  test "a lost start cannot keep an ownerless reservation alive through renewals", c do
    ctx = saved(c)
    {:ok, ready} = Dialer.prepare(ctx.scope, ctx.options)
    {:ok, run, :new} = Control.reserve(ctx.scope, ready.id, ctx.options)
    assert {:error, :owner_lost} = Dialer.renew(ctx.scope, ready.id, ctx.options)
    assert %{state: :ended, reason: :owner_lost} = ended(ctx, run)
    assert {:ok, %{state: :ended}} = Dialer.start(ctx.scope, ready.id, ctx.options)
  end

  test "an unreachable owner node grants no takeover or lease renewal", c do
    ctx = saved(c)
    {:ok, ready} = Dialer.prepare(ctx.scope, ctx.options)

    {:ok, run, :new} =
      Store.reserve(Repo, ctx.scope, ready.id, "absent@other", &DateTime.utc_now/0)

    assert {:error, :unavailable} = Dialer.status(ctx.scope, run.id, ctx.options)
    assert {:error, :unavailable} = Dialer.renew(ctx.scope, run.id, ctx.options)
    assert {:ok, ^run} = Control.fetch(ctx.scope, run.id, ctx.options)
    assert [] == Registry.lookup(Dialer.Registry, run.run_id)
  end

  for reason <- [:hangup, :connection_timeout] do
    @reason reason
    test "#{reason} retires the exact tree even when its authority cannot respond", c do
      timeout = if @reason == :hangup, do: 30_000, else: 800
      ctx = saved(%{c | options: Keyword.put(c.options, :dialer_offer_timeout_ms, timeout)})
      %{run: run} = ready(ctx)

      assert {:ok, mon} =
               CallEngine.monitor_room_completion(ctx.tenant, run.room_id, run.incarnation_id)

      CallEngine.TestCallStartup.hold_room(ctx.tenant, run.room_id, fn ->
        if @reason == :hangup, do: Dialer.stop(ctx.scope, run.id, :hangup, ctx.options)
        assert_receive {:DOWN, ^mon, :process, _, _}, 6_000
      end)

      assert %{state: :ended, reason: @reason} = ended(ctx, run)
    end
  end

  test "a crashed owner cannot be resurrected and recovery retires its exact reservation", c do
    ctx = saved(c)
    %{run: run} = ready(ctx)
    [{owner, _}] = Registry.lookup(Dialer.Registry, run.run_id)

    assert {:ok, monitor} =
             CallEngine.monitor_room_completion(ctx.tenant, run.room_id, run.incarnation_id)

    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^monitor, :process, _, _}, 3_000
    expire_lease(run)
    {:ok, abandoned} = Store.fetch(Repo, ctx.scope, run.id, &DateTime.utc_now/0)
    Dialer.recover(abandoned, c.options)
    assert %{state: :ended, reason: :owner_lost} = ended(ctx, run)
    assert {:ok, %{state: :ended}} = Dialer.start(ctx.scope, run.id, c.options)
    assert [] == Registry.lookup(Dialer.Registry, run.run_id)
  end

  defp expire_lease(run) do
    Repo.get!(DialerRun, run.id)
    |> Ecto.Changeset.change(lease_until: DateTime.add(DateTime.utc_now(), -1))
    |> Repo.update!()
  end

  defp ended(ctx, run) do
    wait_until(
      fn -> Store.fetch(Repo, ctx.scope, run.id, &DateTime.utc_now/0) end,
      fn
        {:ok, %{state: :ended} = final} -> final
        _ -> nil
      end,
      System.monotonic_time(:millisecond) + 4_000
    )
  end
end
