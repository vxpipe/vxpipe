defmodule Vxpipe.Persistence.Dialer.UsageTest do
  use Vxpipe.Persistence.DataCase, async: true

  alias Vxpipe.CallEngine.Usage.{Observation, Attribution, Measurement, ProviderContext}
  alias Vxpipe.Calls.Dialer.Usage
  alias Vxpipe.Calls.PublicId
  alias Vxpipe.Persistence.Dialer.{Store, UsageStore}
  alias Vxpipe.Persistence.Schema.{DialerObservation, UsageObservation}
  alias Vxpipe.Persistence.Test.DialerFixture

  setup do
    %{run: run} = ctx = DialerFixture.active(PublicId.tenant_key())
    options = [dialer_usage_repository: {UsageStore, Repo}]
    Map.merge(ctx, %{options: options, sample: observation(run)})
  end

  test "failed and interrupted model work is counted once, independently of call history", ctx do
    assert {:ok, _} = Usage.record(ctx.sample, ctx.options)
    assert {:ok, _} = Usage.record(ctx.sample, ctx.options)

    assert {:error, :usage_observation_conflict} =
             Usage.record(%{ctx.sample | outcome: :cancelled}, ctx.options)

    assert {:ok, %{incomplete: false, amounts: [amount]}} = Usage.summary(ctx.run, ctx.options)
    assert amount.quantity == 11
    assert amount.provider.model == "local"

    unknown = %{
      ctx.sample
      | id: "interrupted",
        attempt_id: "unsure",
        outcome: :in_progress,
        measurement: nil
    }

    assert {:ok, _} = Usage.record(unknown, ctx.options)
    assert {:ok, ended} = Store.finish(Repo, ctx.run, :owner_lost, DateTime.utc_now())
    assert {:ok, _} = Usage.record(unknown, ctx.options)

    assert {:ok, %{incomplete: true, unknown_attempts: 1, amounts: [^amount]}} =
             Usage.summary(ended, ctx.options)

    assert Repo.aggregate(DialerObservation, :count) == 2
    assert Repo.aggregate(UsageObservation, :count) == 0

    assert {:error, :call_not_found} =
             Vxpipe.Persistence.UsageStore.fetch_usage_amounts(
               Repo,
               ctx.run.draft.tenant_key,
               ctx.run.run_id
             )

    assert {:ok, 1} = Store.purge(Repo, ctx.run.expires_at, 5)
    assert Repo.aggregate(DialerObservation, :count) == 0
    assert {:error, :not_found} = Usage.record(ctx.sample, ctx.options)
    assert {:error, :not_found} = Usage.summary(ended, ctx.options)
  end

  test "the tenant, room, incarnation and hard expiry are mandatory, including after a crash",
       ctx do
    sample = ctx.sample

    wrong = [
      %{ctx.sample | tenant_id: PublicId.tenant_key()},
      %{ctx.sample | call_id: PublicId.uuid()},
      put_in(sample.attribution.room_id, "stale-room"),
      put_in(sample.attribution.incarnation_id, "stale-incarnation")
    ]

    for sample <- wrong, do: assert({:error, :not_found} = Usage.record(sample, ctx.options))

    %{run: old} =
      DialerFixture.active(ctx.run.draft.tenant_key, now: DateTime.add(ctx.now, -3601, :second))

    assert {:error, :not_found} = Usage.record(observation(old), ctx.options)
    refute Repo.exists?(DialerObservation)
  end

  test "the supervised writer settles a queued final observation independently of the editor",
       ctx do
    writer = start_supervised!({Vxpipe.Calls.Dialer.Meter, [name: nil] ++ ctx.options})
    :ok = Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), writer)
    send(writer, {:dialer_usage, ctx.run.expires_at, [ctx.sample, ctx.sample]})
    assert {:ok, _} = Store.finish(Repo, ctx.run, :owner_lost, DateTime.utc_now())
    _ = :sys.get_state(writer)
    assert {:ok, %{amounts: [amount], incomplete: true}} = Usage.summary(ctx.run, ctx.options)
    assert amount.quantity == 11
    send(writer, {:dialer_usage, DateTime.add(ctx.now, -1), [%{ctx.sample | id: "expired"}]})
    _ = :sys.get_state(writer)
    assert Repo.aggregate(DialerObservation, :count) == 1
  end

  test "evidence cannot be released if a database lock wait crosses expiry", ctx do
    assert {:error, :not_found} = UsageStore.observations(__MODULE__, ctx.run)
  end

  # Simulate the row matching the initial query and returning after the deadline.
  def transaction(operation, _) do
    {:ok, operation.()}
  catch
    {:rollback, reason} -> {:error, reason}
  end

  def one(_, _),
    do: %{
      run_id: PublicId.uuid(),
      tenant_key: "owner",
      reason: :hangup,
      expires_at: DateTime.add(DateTime.utc_now(), -1)
    }

  def all(_, _), do: []
  def rollback(reason), do: throw({:rollback, reason})

  defp observation(run) do
    {:ok, provider} =
      ProviderContext.new(name: "fixture", model: "local", integration_id: "fixture-test")

    {:ok, attribution} =
      Attribution.new(
        room_id: run.room_id,
        incarnation_id: run.incarnation_id,
        participant_id: "agent",
        activation_id: "active"
      )

    {:ok, measurement} =
      Measurement.new(
        component: "input_tokens",
        unit: :tokens,
        quantity: 11,
        mode: :delta,
        status: :final,
        provenance: :provider_reported
      )

    {:ok, observation} =
      Observation.new(
        id: "observed",
        tenant_id: run.draft.tenant_key,
        call_id: run.run_id,
        attempt_id: "attempt",
        capability: :model_inference,
        provider: provider,
        attribution: attribution,
        measurement: measurement,
        outcome: :failed,
        observed_at: DateTime.utc_now(:millisecond)
      )

    observation
  end
end
