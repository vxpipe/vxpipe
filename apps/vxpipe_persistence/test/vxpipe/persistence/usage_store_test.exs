defmodule Vxpipe.Persistence.UsageStoreTest do
  use Vxpipe.Persistence.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Vxpipe.CallEngine.Archive.Fact

  alias Vxpipe.CallEngine.Usage.{
    ArchiveProjection,
    Attribution,
    Measurement,
    Observation,
    ProviderContext,
    TelephonyAttempt
  }

  alias Vxpipe.Calls.{Principal, UsageReport}

  alias Vxpipe.Persistence.{ArchiveStore, EctoStorage, Repo, TestBillingLookup, UsageStore}

  alias Vxpipe.Persistence.Schema.{
    Call,
    UsageAmount,
    UsageObservation
  }

  alias Vxpipe.Persistence.Schema.CallFact, as: StoredCallFact
  alias Vxpipe.Persistence.Test.UsageFixture

  @tenant_key "USAGEPROJECTION1"
  @call_id "11111111-2222-4333-8444-555555555555"
  @room_id "66666666-7777-4888-8999-000000000000"
  @incarnation_id "rinc-usage-persistence"
  @observed_at ~U[2026-09-12 09:00:00.000000Z]

  setup do
    tenant = UsageFixture.tenant(@tenant_key)
    call = UsageFixture.call(tenant, @call_id, @room_id, @incarnation_id, @observed_at)

    options = [
      archive_repository: {ArchiveStore, Repo},
      usage_repository: {UsageStore, Repo}
    ]

    principal = %Principal{
      tenant_key: @tenant_key,
      api_key_id: "api-key-usage",
      scopes: MapSet.new([:calls])
    }

    [call: call, options: options, principal: principal]
  end

  test "private clip usage keeps local samples, reported windows and charges separate on replay",
       context do
    {:ok, provider} = ProviderContext.new(name: "fixture", model: "finite")

    {:ok, attribution} =
      Attribution.new(
        room_id: @room_id,
        incarnation_id: @incarnation_id,
        participant_id: "participant-agent",
        activation_id: "activation-agent",
        service_interval_id: "agent-job-1"
      )

    events = [
      {"submitted_audio_samples", :samples, :locally_measured, 16_333},
      {"recognized_audio_duration", :milliseconds, :provider_reported, 400},
      {"cost", {:currency, "USD"}, :billing_lookup, Decimal.new("0.0012")}
    ]

    for {{component, unit, source, quantity}, seq} <- Enum.with_index(events, 1) do
      assert {:ok, measurement} =
               Measurement.new(
                 component: component,
                 unit: unit,
                 quantity: quantity,
                 mode: :delta,
                 status: :final,
                 provenance: source
               )

      {:ok, event} =
        Observation.new(
          id: "speech-job-#{seq}",
          tenant_id: @tenant_key,
          call_id: @call_id,
          attempt_id: "agent-clip-1",
          capability: :speech_to_text,
          provider: provider,
          attribution: attribution,
          measurement: measurement,
          outcome: :succeeded,
          observed_at: DateTime.add(@observed_at, seq, :second)
        )

      fact = engine_fact(event, seq)
      assert :ok = EctoStorage.write(context.options, fact)
      assert :ok = EctoStorage.write(context.options, fact)
    end

    # The migration checks this JSON path even when projection has not run yet.
    assert %{rows: [[1]]} =
             Repo.query!("""
             SELECT count(*) FROM call_facts
             WHERE kind = 'usage_observed' AND payload #>> '{measurement,unit}' = 'samples'
             """)

    assert {:ok, report} =
             Vxpipe.Calls.fetch_usage_report(context.principal, @call_id, context.options)

    assert length(report.amounts) == 3
    assert length(report.totals) == 3
    amounts = Map.new(report.amounts, &{&1.unit, &1})
    assert amounts.samples.component == "submitted_audio_samples"
    assert amounts.samples.provenance == :locally_measured
    assert amounts.samples.quantity == 16_333
    assert amounts.milliseconds.provenance == :provider_reported
    assert amounts.milliseconds.quantity == 400
    assert Decimal.equal?(amounts[{:currency, "USD"}].quantity, Decimal.new("0.0012"))
    assert Enum.all?(report.amounts, &(&1.attribution.activation_id == "activation-agent"))
    assert Enum.all?(report.totals, &(&1.amount_count == 1 and &1.capability == :speech_to_text))
  end

  test "immutable usage retry accepts database timestamp precision without accepting changed content",
       context do
    source = %{
      observation("usage-millisecond-retry", "attempt-millisecond-retry", 10, 1, :final)
      | observed_at: ~U[2026-09-12 09:00:00.000Z]
    }

    assert {:ok, stored} = Vxpipe.Calls.store_usage_observation(source, context.options)
    assert {:ok, ^stored} = Vxpipe.Calls.store_usage_observation(source, context.options)
    assert Repo.aggregate(UsageObservation, :count) == 1

    assert {:error, :usage_observation_conflict} =
             Vxpipe.Calls.store_usage_observation(%{source | outcome: :failed}, context.options)

    assert {:error, :usage_observation_conflict} =
             Vxpipe.Calls.store_usage_observation(
               %{source | observed_at: DateTime.add(source.observed_at, 1, :millisecond)},
               context.options
             )
  end

  test "managed usage requires the stored room and incarnation", context do
    context.call
    |> Ecto.Changeset.change(gateway_cleanup_required: true, incarnation_binding_verified: true)
    |> Repo.update!()

    source = observation("managed-usage", "managed-attempt", 1, 1, :final)
    foreign_room = %{source | attribution: %{source.attribution | room_id: "foreign-room"}}

    foreign_incarnation = %{
      source
      | attribution: %{source.attribution | incarnation_id: "foreign-incarnation"}
    }

    assert {:error, :call_room_mismatch} =
             Vxpipe.Calls.store_usage_observation(foreign_room, context.options)

    assert {:error, :call_incarnation_mismatch} =
             Vxpipe.Calls.store_usage_observation(foreign_incarnation, context.options)

    assert Repo.aggregate(UsageObservation, :count) == 0
    assert {:ok, ^source} = Vxpipe.Calls.store_usage_observation(source, context.options)
  end

  test "cancelled managed failures retain final usage without changing lifecycle evidence",
       context do
    failed =
      context.call
      |> Ecto.Changeset.change(
        gateway_cleanup_required: true,
        incarnation_binding_verified: true,
        state: :failed,
        ended_at: @observed_at,
        terminal_reason: :startup_unknown,
        hangup_requested_at: @observed_at
      )
      |> Repo.update!()

    source = observation("failed-managed-usage", "failed-managed-attempt", 1, 1, :final)
    assert {:ok, ^source} = Vxpipe.Calls.store_usage_observation(source, context.options)
    assert {:ok, ^source} = Vxpipe.Calls.store_usage_observation(source, context.options)
    assert Repo.get!(Call, context.call.id) == failed
    assert Repo.aggregate(UsageObservation, :count) == 1

    foreign = %{source | attribution: %{source.attribution | incarnation_id: "replacement"}}

    assert {:error, :call_incarnation_mismatch} =
             Vxpipe.Calls.store_usage_observation(foreign, context.options)
  end

  for outcome <- [:failed, :unknown] do
    @terminal_outcome outcome
    test "managed failures without hangup retain #{outcome} carrier batches without completing cleanup",
         context do
      failed =
        context.call
        |> Ecto.Changeset.change(
          gateway_cleanup_required: true,
          incarnation_binding_verified: true,
          state: :failed,
          ended_at: @observed_at,
          terminal_reason: :startup_unknown
        )
        |> Repo.update!()

      {:ok, provider} = ProviderContext.new(name: "carrier-fixture")

      {:ok, attempt, started} =
        TelephonyAttempt.start(
          %{
            tenant_id: @tenant_key,
            call_id: @call_id,
            room_id: @room_id,
            incarnation_id: @incarnation_id,
            participant_id: "participant-caller"
          },
          "failed-managed-carrier",
          provider,
          @observed_at
        )

      {_attempt, {:ok, terminal}} =
        TelephonyAttempt.finish(attempt, @terminal_outcome, @observed_at,
          provenance: :locally_measured
        )

      batch = started ++ terminal
      assert length(batch) == 2

      for _delivery <- 1..2, source <- batch do
        assert {:ok, ^source} = Vxpipe.Calls.store_usage_observation(source, context.options)
      end

      assert Repo.aggregate(UsageObservation, :count) == 2
      assert Repo.get!(Call, context.call.id) == failed
      assert failed.hangup_requested_at == nil
      assert failed.gateway_cleanup_completed_at == nil

      for source <- batch,
          {field, reason} <- [
            room_id: :call_room_mismatch,
            incarnation_id: :call_incarnation_mismatch
          ] do
        foreign = %{source | attribution: Map.replace!(source.attribution, field, "replacement")}

        assert {:error, ^reason} =
                 Vxpipe.Calls.store_usage_observation(foreign, context.options)
      end
    end
  end

  test "legacy failed usage remains unavailable with or without cancellation intent", context do
    source = observation("unacknowledged-usage", "unacknowledged-attempt", 1, 1, :final)

    for intent <- [nil, @observed_at] do
      Repo.get!(Call, context.call.id)
      |> Ecto.Changeset.change(
        gateway_cleanup_required: false,
        incarnation_binding_verified: true,
        state: :failed,
        ended_at: @observed_at,
        terminal_reason: :startup_unknown,
        hangup_requested_at: intent
      )
      |> Repo.update!()

      assert {:error, :call_not_started} =
               Vxpipe.Calls.store_usage_observation(source, context.options)
    end

    assert Repo.aggregate(UsageObservation, :count) == 0
  end

  test "conflicting STT evidence survives storage and blocks billing", context do
    alias Vxpipe.CallEngine.Provider.SpeechToText.Signal
    alias Vxpipe.CallEngine.Usage.SpeechToTextSession

    identity = %{
      tenant_id: @tenant_key,
      room_id: @room_id,
      incarnation_id: @incarnation_id,
      participant_id: "caller"
    }

    {:ok, provider} = ProviderContext.new(name: "offline")

    session =
      SpeechToTextSession.start(identity, "stt-attempt", "interval", @call_id, nil, provider)

    {session, [start]} = SpeechToTextSession.accept_input(session, @observed_at)

    {session, []} =
      SpeechToTextSession.observe_signal(
        session,
        %Signal{
          kind: :turn_started,
          provider_sequence: 1,
          provider_turn_index: 0,
          request_id: "r1"
        },
        false,
        @observed_at
      )

    {session, []} =
      SpeechToTextSession.observe_signal(
        session,
        %Signal{
          kind: :transcript_updated,
          provider_sequence: 2,
          provider_turn_index: 0,
          request_id: "r2",
          text: "hello"
        },
        false,
        @observed_at
      )

    {_, [terminal]} = SpeechToTextSession.finish(session, :failed, DateTime.add(@observed_at, 1))
    assert :ok = EctoStorage.write(context.options, engine_fact(start, 1))
    assert :ok = EctoStorage.write(context.options, engine_fact(terminal, 2))

    options =
      Keyword.merge(context.options,
        billing_lookup_timeout: 100,
        billing_lookup:
          {TestBillingLookup,
           %{owner: self(), release_ref: make_ref(), response: {:ok, :pending}}}
      )

    assert {:ok, %{candidate_count: 1, unavailable_count: 1, lookup_count: 0}} =
             Vxpipe.Calls.enrich_usage_billing(context.principal, @call_id, options)

    refute_received {:billing_lookup_started, _, _}
  end

  test "a bound stream settles new usage exactly once across retries", %{
    call: call,
    options: options
  } do
    first = engine_fact(observation("first", "attempt", 10, 1, :final, mode: :delta), 1)
    next = engine_fact(observation("next", "attempt", 15, 2, :final, mode: :delta), 2)
    assert {:ok, stream} = EctoStorage.write_stream(options, first, nil)
    before = Repo.get_by!(UsageAmount, call_id: call.id, attempt_id: "attempt")
    assert before.quantity == Decimal.new(10)
    assert {:ok, ^stream} = EctoStorage.write_stream(options, next, stream)
    counts = write_counts()
    assert {:ok, ^stream} = EctoStorage.write_stream(options, next, stream)
    assert write_counts() == counts
    updated = Repo.get!(UsageAmount, before.id)
    assert updated.quantity == Decimal.new(25)
    assert updated.observation_ids == ["first", "next"]
  end

  test "a new delta and retry read only the affected attempt", %{call: call, options: options} do
    for i <- 1..24 do
      event = observation("usage-#{i}", "other-#{i}", i, 1, :final)
      assert :ok = EctoStorage.write(options, engine_fact(event, i))
    end

    first = observation("first", "target", 10, 1, :final, mode: :delta)
    second = observation("second", "target", 15, 2, :final, mode: :delta)
    assert :ok = EctoStorage.write(options, engine_fact(first, 25))
    before = Repo.get_by!(UsageAmount, call_id: call.id, attempt_id: "target")
    assert before.quantity == Decimal.new(10)
    assert before.observation_ids == [first.id]

    fact = engine_fact(second, 26)
    {changes, reads} = measure_usage_reads(fn -> measured_write(fact, options) end)
    assert changes == %{facts: {1, 0, 0}, observations: {1, 0, 0}, amounts: {0, 1, 0}}
    updated = Repo.get!(UsageAmount, before.id)
    assert updated.quantity == Decimal.new(25)
    assert updated.observation_ids == [first.id, second.id]

    {retry_changes, retry_reads} = measure_usage_reads(fn -> measured_write(fact, options) end)
    assert retry_changes == %{facts: {0, 0, 0}, observations: {0, 0, 0}, amounts: {0, 0, 0}}
    assert Repo.get!(UsageAmount, before.id) == updated

    # Only the two target observations are needed. A retry also reads its
    # original observation to validate the immutable event identity.
    assert {reads, retry_reads} ==
             {%{observations: 2, amounts: 0}, %{observations: 3, amounts: 0}}

    assert {:ok, observations} = UsageStore.fetch_usage_observations(Repo, @tenant_key, @call_id)
    assert length(observations) == 26
    assert {:ok, amounts} = UsageStore.fetch_usage_amounts(Repo, @tenant_key, @call_id)
    assert length(amounts) == 25
  end

  test "an event without a measurement stores evidence without recalculating amounts" do
    first = observation("measured", "attempt", 100, 1, :final)
    assert {:ok, _} = UsageStore.store_usage_observation(Repo, first)

    event = %{first | id: "status-only", measurement: nil, source_sequence: 2}

    assert {{:ok, stored}, %{amounts: 0, observations: 0}} =
             measure_usage_reads(fn -> UsageStore.store_usage_observation(Repo, event) end)

    assert stored.measurement == nil
    assert {:ok, [amount]} = UsageStore.fetch_usage_amounts(Repo, @tenant_key, @call_id)
    assert amount.quantity == 100
    assert amount.observation_ids == [first.id]
  end

  test "replay repairs just its attempt and rejects a reused ID across attempts", %{call: call} do
    a = observation("event-A", "attempt-A", 10, 1, :final)
    b = observation("event-B", "attempt-B", 20, 1, :final)
    assert {:ok, _} = UsageStore.store_usage_observation(Repo, a)
    assert {:ok, _} = UsageStore.store_usage_observation(Repo, b)

    assert {:error, :usage_observation_conflict} =
             UsageStore.store_usage_observation(Repo, %{b | id: a.id})

    amount = Repo.get_by!(UsageAmount, call_id: call.id, attempt_id: a.attempt_id)
    obsolete = copy_amount(amount, call.id, "obsolete")
    Repo.delete!(amount)
    assert {:ok, _} = UsageStore.store_usage_observation(Repo, b)
    assert Repo.get!(UsageAmount, obsolete.id) == obsolete
    refute Repo.get_by(UsageAmount, call_id: call.id, public_id: amount.public_id)

    assert {:ok, _} = UsageStore.store_usage_observation(Repo, a)
    refute Repo.get(UsageAmount, obsolete.id)
    assert {:ok, amounts} = UsageStore.fetch_usage_amounts(Repo, @tenant_key, @call_id)

    assert Enum.sort(Enum.map(amounts, &{&1.attempt_id, &1.quantity})) ==
             [{a.attempt_id, 10}, {b.attempt_id, 20}]
  end

  test "a new measurement removes an obsolete amount key from the same attempt", context do
    first = observation("old", "attempt", 10, 1, :estimate)
    final = observation("new", "attempt", 25, 2, :final)
    assert :ok = EctoStorage.write(context.options, engine_fact(first, 1))

    amount = Repo.get_by!(UsageAmount, call_id: context.call.id)
    Repo.update!(Ecto.Changeset.change(amount, public_id: "legacy-key"))

    changes = measured_write(engine_fact(final, 2), context.options)
    assert changes.amounts == {1, 0, 1}
    assert_usage(context.call, [first, final], [final])
  end

  test "replaying an unmeasured attempt deletes only its stray amount", %{call: call} do
    a = observation("event-A", "attempt-A", 10, 1, :final)
    b = %{observation("event-B", "attempt-B", 20, 1, :final) | measurement: nil}
    assert {:ok, _} = UsageStore.store_usage_observation(Repo, a)
    assert {:ok, _} = UsageStore.store_usage_observation(Repo, b)
    amount = Repo.get_by!(UsageAmount, call_id: call.id)
    stray = copy_amount(%{amount | attempt_id: b.attempt_id}, call.id, "stray")
    assert {:ok, _} = UsageStore.store_usage_observation(Repo, b)
    refute Repo.get(UsageAmount, stray.id)
    assert Repo.get!(UsageAmount, amount.id) == amount
  end

  test "a correction leaves the other amounts for the same turn and attempt untouched",
       %{call: call, options: options} do
    input = observation("input", "model", 10, 1, :final, component: "input_tokens")
    output = observation("output", "model", 15, 1, :final, component: "output_tokens")

    correction =
      observation("correction", "model", 17, 2, :correction, component: "output_tokens")

    assert :ok = EctoStorage.write(options, engine_fact(input, 1))
    assert :ok = EctoStorage.write(options, engine_fact(output, 2))
    sibling = Repo.get_by!(UsageAmount, call_id: call.id, component: "input_tokens")
    assert sibling.quantity == Decimal.new(10)
    assert sibling.observation_ids == [input.id]

    fact = engine_fact(correction, 3)
    assert %{amounts: {0, 1, 0}} = measured_write(fact, options)
    assert %{amounts: {0, 0, 0}} = measured_write(fact, options)
    assert Repo.get!(UsageAmount, sibling.id) == sibling
    updated = Repo.get_by!(UsageAmount, call_id: call.id, component: "output_tokens")
    assert updated.quantity == Decimal.new(17)
    assert updated.observation_ids == [correction.id]
  end

  test "usage updates and retries write only changed rows", %{call: call, options: options} do
    estimate = observation("usage-A", "attempt-A", 100, 1, :estimate)
    other = observation("usage-B", "attempt-B", 40, 1, :final)
    final = observation("usage-C", "attempt-A", 160, 2, :final)
    late = observation("usage-D", "attempt-A", 120, 3, :estimate)
    correction = observation("usage-E", "attempt-A", 170, 4, :correction)

    steps = [
      {estimate, [estimate], {1, 0, 0}},
      {other, [estimate, other], {1, 0, 0}},
      {final, [final, other], {0, 1, 0}},
      {late, [final, other], {0, 0, 0}},
      {correction, [correction, other], {0, 1, 0}}
    ]

    steps
    |> Enum.with_index(1)
    |> Enum.reduce({[], []}, fn {{event, amounts, writes}, seq}, {prior, effective} ->
      fact = engine_fact(event, seq)
      events = prior ++ [event]
      assert_usage(call, prior, effective)
      actual = measured_write(fact, options)
      assert_usage(call, events, amounts)
      assert actual == %{facts: {1, 0, 0}, observations: {1, 0, 0}, amounts: writes}

      replay = measured_write(fact, options)
      assert_usage(call, events, amounts)
      assert replay == %{facts: {0, 0, 0}, observations: {0, 0, 0}, amounts: {0, 0, 0}}
      {events, amounts}
    end)
  end

  test "a correction preserves the reported currency precision on update and replay",
       %{call: call, options: options} do
    money = [component: "cost", unit: {:currency, "USD"}, provenance: :billing_lookup]
    initial = observation("cost-initial", "billing", "0.01", 1, :final, money)
    corrected = observation("cost-correction", "billing", "0.0100", 2, :correction, money)
    fact = engine_fact(corrected, 2)

    assert :ok = EctoStorage.write(options, engine_fact(initial, 1))
    assert_usage(call, [initial], [initial])

    assert %{amounts: {0, 1, 0}} = measured_write(fact, options)
    assert_usage(call, [initial, corrected], [corrected])

    assert %{amounts: {0, 0, 0}} = measured_write(fact, options)
    assert_usage(call, [initial, corrected], [corrected])
  end

  test "retry repairs missing amounts without duplicating history", %{
    call: call,
    options: options
  } do
    first = observation("usage-A", "attempt-A", 100, 1, :final)
    other = observation("usage-B", "attempt-B", 40, 1, :final)
    events = [first, other]
    fact = engine_fact(first, 1)
    assert :ok = EctoStorage.write(options, fact)
    assert :ok = EctoStorage.write(options, engine_fact(other, 2))
    assert_usage(call, events, events)
    Repo.delete!(Repo.get_by!(UsageAmount, call_id: call.id, attempt_id: first.attempt_id))
    assert_usage(call, events, [other])

    actual = measured_write(fact, options)

    assert_usage(call, events, events)
    assert actual == %{facts: {0, 0, 0}, observations: {0, 0, 0}, amounts: {1, 0, 0}}
  end

  test "retry corrects stale amounts and deletes obsolete ones only for the target call",
       %{call: call, options: options} do
    event = observation("usage-A", "attempt-A", 100, 1, :final)
    fact = engine_fact(event, 1)
    assert :ok = EctoStorage.write(options, fact)
    assert_usage(call, [event], [event])

    amount = Repo.get_by!(UsageAmount, call_id: call.id)
    stale = Repo.update!(Ecto.Changeset.change(amount, quantity: Decimal.new(99)))
    tenant = Repo.get!(Vxpipe.Persistence.Schema.Tenant, call.tenant_id)

    other =
      UsageFixture.call(
        tenant,
        Ecto.UUID.generate(),
        Ecto.UUID.generate(),
        "rinc-other",
        @observed_at
      )

    obsolete = copy_amount(amount, call.id, "obsolete")
    unrelated = copy_amount(amount, other.id, "obsolete")
    assert Repo.get!(UsageAmount, stale.id).quantity == Decimal.new(99)

    writes = measured_write(fact, options)

    assert writes == %{facts: {0, 0, 0}, observations: {0, 0, 0}, amounts: {0, 1, 1}}
    assert_usage(call, [event], [event])
    assert Repo.get!(UsageAmount, stale.id).quantity == Decimal.new(100)
    refute Repo.get(UsageAmount, obsolete.id)
    assert Repo.get!(UsageAmount, unrelated.id) == unrelated
  end

  test "delta updates retain the row and sum each delivery once", %{call: call, options: options} do
    first = observation("delta-A", "attempt-delta", 10, 1, :final, mode: :delta)
    second = observation("delta-B", "attempt-delta", 15, 2, :final, mode: :delta)
    fact = engine_fact(second, 2)
    assert :ok = EctoStorage.write(options, engine_fact(first, 1))
    assert_usage(call, [first], [first])
    initial = Repo.get_by!(UsageAmount, call_id: call.id)

    assert %{amounts: {0, 1, 0}} = measured_write(fact, options)
    updated = Repo.get!(UsageAmount, initial.id)
    assert updated.inserted_at == initial.inserted_at
    assert updated.public_id == initial.public_id
    assert updated.observation_ids == [first.id, second.id]
    assert updated.quantity == Decimal.new(25)

    assert %{amounts: {0, 0, 0}} = measured_write(fact, options)
    assert Repo.get!(UsageAmount, initial.id) == updated
  end

  test "asynchronously stored facts maintain effective amounts and tenant-safe totals", context do
    first = observation("usage-observation-1", "model-attempt-1", 100, 1, :estimate)
    final = observation("usage-observation-2", "model-attempt-1", 160, 2, :final)
    second_attempt = observation("usage-observation-3", "model-attempt-2", 40, 1, :final)
    second_attempt_fact = engine_fact(second_attempt, 3)

    assert :ok = EctoStorage.write(context.options, engine_fact(first, 1))
    assert :ok = EctoStorage.write(context.options, engine_fact(final, 2))
    assert :ok = EctoStorage.write(context.options, second_attempt_fact)
    assert :ok = EctoStorage.write(context.options, second_attempt_fact)

    assert {:ok, %UsageReport{} = report} =
             Vxpipe.Calls.fetch_usage_report(context.principal, @call_id, context.options)

    assert length(report.amounts) == 2
    assert [total] = report.totals
    assert total.quantity == 200
    assert total.amount_count == 2
    assert total.capability == :model_inference
    assert total.participant_id == "participant-agent"
    assert total.turn_id == "turn-usage"
    assert total.unit == :tokens
    assert total.provenance == :provider_reported

    assert Enum.map(report.amounts, & &1.provider.request_id) == [
             "provider-request-model-attempt-1",
             "provider-request-model-attempt-2"
           ]

    assert Repo.aggregate(StoredCallFact, :count) == 3
    assert Repo.aggregate(UsageObservation, :count) == 3
    assert Repo.aggregate(UsageAmount, :count) == 2

    conflicting = observation("usage-observation-4", "model-attempt-2", 41, 1, :final)

    assert {:discard, :conflicting_delivery} =
             EctoStorage.write(context.options, engine_fact(conflicting, 4))

    assert Repo.aggregate(StoredCallFact, :count) == 4
    assert Repo.aggregate(UsageObservation, :count) == 3

    assert {:ok, %UsageReport{totals: [unchanged_total]}} =
             Vxpipe.Calls.fetch_usage_report(context.principal, @call_id, context.options)

    assert unchanged_total.quantity == 200

    other_tenant = %{context.principal | tenant_key: "OTHERPROJECTION2"}

    assert {:error, :call_not_found} =
             Vxpipe.Calls.fetch_usage_report(other_tenant, @call_id, context.options)

    unauthorized = %{context.principal | scopes: MapSet.new([:admin])}

    assert {:error, :insufficient_scope} =
             Vxpipe.Calls.fetch_usage_report(unauthorized, @call_id, context.options)
  end

  for model <- ~w(gemini-live-1 gemini-4-live gemini-3.8-live gemini-live-duplex-1) do
    @tag speech_model: model
    test "#{model} keeps local speech time separate from provider duration through archive replay",
         context do
      model = context.speech_model
      {:ok, provider} = ProviderContext.new(name: "google", model: model)
      reports = if model == "gemini-live-duplex-1", do: [2_000, 250, 250], else: []

      events = [
        {"egress_audio", :locally_measured, 40}
        | Enum.map(reports, &{"voice_audio", :provider_reported, &1})
      ]

      for {{component, source, ms}, seq} <- Enum.with_index(events, 1) do
        {:ok, measurement} =
          Measurement.new(
            component: component,
            unit: :milliseconds,
            quantity: ms,
            mode: :delta,
            status: :final,
            provenance: source
          )

        {:ok, attribution} =
          Attribution.new(
            room_id: @room_id,
            incarnation_id: @incarnation_id,
            participant_id: "participant-agent",
            activation_id: "activation-agent"
          )

        {:ok, event} =
          Observation.new(
            id: "speech-#{seq}",
            tenant_id: @tenant_key,
            call_id: @call_id,
            attempt_id: "turn-#{seq}",
            capability: :speech_to_speech,
            provider: provider,
            attribution: attribution,
            measurement: measurement,
            outcome: :succeeded,
            observed_at: DateTime.add(@observed_at, seq, :second)
          )

        fact = engine_fact(event, seq)
        assert :ok = EctoStorage.write(context.options, fact)
        assert :ok = EctoStorage.write(context.options, fact)
      end

      assert {:ok, report} =
               Vxpipe.Calls.fetch_usage_report(context.principal, @call_id, context.options)

      assert Enum.sort(Enum.map(report.amounts, &{&1.component, &1.provenance, &1.quantity})) ==
               Enum.sort(events)

      totals =
        for total <- report.totals do
          assert total.capability == :speech_to_speech
          assert total.provider_name == "google" and total.model == model
          assert total.unit == :milliseconds
          {total.provenance, total.quantity, total.amount_count}
        end

      assert Enum.sort(totals) ==
               if(reports == [],
                 do: [{:locally_measured, 40, 1}],
                 else: [{:locally_measured, 40, 1}, {:provider_reported, 2_500, 3}]
               )
    end
  end

  test "incremental included components and exact currency remain honest", context do
    input =
      observation("usage-input", "model-attempt-included", 100, 1, :final,
        component: "input_tokens",
        included_in: "total_tokens"
      )

    assert :ok = EctoStorage.write(context.options, engine_fact(input, 1))

    assert {:ok, %UsageReport{amounts: [input_amount], totals: []}} =
             Vxpipe.Calls.fetch_usage_report(context.principal, @call_id, context.options)

    assert input_amount.included_in == "total_tokens"

    total =
      observation("usage-total", "model-attempt-included", 160, 2, :final,
        component: "total_tokens"
      )

    output =
      observation("usage-output", "model-attempt-included", 60, 3, :final,
        component: "output_tokens",
        included_in: "total_tokens"
      )

    cost =
      observation("usage-cost", "billing-attempt", "0.0046", 1, :final,
        component: "cost",
        unit: {:currency, "USD"},
        provenance: :billing_lookup
      )

    assert :ok = EctoStorage.write(context.options, engine_fact(total, 2))
    assert :ok = EctoStorage.write(context.options, engine_fact(output, 3))
    assert :ok = EctoStorage.write(context.options, engine_fact(cost, 4))

    assert {:ok, %UsageReport{} = report} =
             Vxpipe.Calls.fetch_usage_report(context.principal, @call_id, context.options)

    assert Enum.map(report.amounts, & &1.component) == [
             "cost",
             "input_tokens",
             "output_tokens",
             "total_tokens"
           ]

    totals = Map.new(report.totals, &{&1.unit, &1.quantity})
    assert totals[:tokens] == 160
    assert Decimal.equal?(totals[{:currency, "USD"}], Decimal.new("0.0046"))
  end

  test "published Decisions charges retain their currencies and exact decimal values on replay",
       context do
    charges = [{"USD", "0.00012345"}, {"USD", "0.00020001"}, {"EUR", "0.00310007"}]

    for {{currency, quantity}, sequence} <- Enum.with_index(charges, 1) do
      charge =
        observation("charge-#{sequence}", "decisions-#{sequence}", quantity, sequence, :final,
          component: "cost",
          unit: {:currency, currency},
          provenance: :billing_lookup
        )

      delivery = engine_fact(%{charge | capability: :decisions}, sequence)
      assert :ok = EctoStorage.write(context.options, delivery)
      assert :ok = EctoStorage.write(context.options, delivery)
    end

    assert {:ok, observations} = UsageStore.fetch_usage_observations(Repo, @tenant_key, @call_id)
    assert {:ok, amounts} = UsageStore.fetch_usage_amounts(Repo, @tenant_key, @call_id)

    assert {:ok, %{"totals" => totals, "amounts" => published}} =
             Vxpipe.Persistence.CallDetailsUsageProjection.project(observations, amounts)

    assert length(published) == 3
    assert Enum.all?(published, &(&1["capability"] == "decisions"))

    assert Map.new(totals, &{&1["unit"]["currency"], {&1["quantity"], &1["amount_count"]}}) ==
             %{"USD" => {"0.00032346", 2}, "EUR" => {"0.00310007", 1}}
  end

  test "delayed billing enrichment commits after call end and cannot revive a purged call",
       context do
    source = observation("usage-before-end", "model-attempt-ended", 160, 1, :final)

    assert {:ok, ^source} = Vxpipe.Calls.store_usage_observation(source, context.options)

    billing_observed_at = DateTime.add(@observed_at, 120, :second)

    {:ok, lookup_result} =
      Vxpipe.Calls.BillingLookupResult.new(
        delivery_id: "provider-bill-ended-v1",
        amount: "0.0046",
        currency: "USD",
        status: :final,
        observed_at: billing_observed_at
      )

    release_ref = make_ref()
    test_pid = self()
    task_supervisor = start_supervised!({Task.Supervisor, []})

    task =
      Task.Supervisor.async_nolink(task_supervisor, fn ->
        Vxpipe.Calls.enrich_usage_billing(
          context.principal,
          @call_id,
          Keyword.put(
            context.options,
            :billing_lookup,
            {TestBillingLookup,
             %{
               owner: test_pid,
               release_ref: release_ref,
               response: {:ok, lookup_result}
             }}
          )
        )
      end)

    assert_receive {:billing_lookup_started, lookup_pid, request}
    assert request.provider.request_id == "provider-request-model-attempt-ended"

    ended_at = DateTime.add(@observed_at, 60, :second)

    context.call
    |> Call.changeset(%{state: :ended, ended_at: ended_at})
    |> Repo.update!()

    send(lookup_pid, {:release_billing_lookup, release_ref})

    assert {:ok, %{stored_count: 1}} = Task.await(task)

    persisted_call = Repo.get!(Call, context.call.id)
    assert persisted_call.state == :ended
    assert persisted_call.ended_at == ended_at

    assert {:ok, %UsageReport{} = report} =
             Vxpipe.Calls.fetch_usage_report(context.principal, @call_id, context.options)

    assert Enum.any?(report.amounts, fn amount ->
             amount.provenance == :billing_lookup and amount.unit == {:currency, "USD"} and
               Decimal.equal?(amount.quantity, Decimal.new("0.0046"))
           end)

    Repo.delete!(persisted_call)

    assert {:error, :call_not_found} =
             Vxpipe.Calls.enrich_usage_billing(
               context.principal,
               @call_id,
               Keyword.put(
                 context.options,
                 :billing_lookup,
                 {TestBillingLookup,
                  %{
                    owner: self(),
                    release_ref: make_ref(),
                    response: {:ok, lookup_result}
                  }}
               )
             )

    refute_receive {:billing_lookup_started, _lookup_pid, _request}
    assert Repo.aggregate(Call, :count) == 0
    assert Repo.aggregate(UsageObservation, :count) == 0
  end

  test "carrier billing target survives call completion and resolves the pinned service",
       context do
    alias Vxpipe.CallEngine.ResolvedCallPlan
    alias Vxpipe.CallEngine.ResolvedCallPlan.Participant
    alias Vxpipe.CallEngine.Telephony.ServiceReference

    reference = %ServiceReference{
      tenant_id: @tenant_key,
      service_id: "stored-service",
      name: "telnyx",
      provider: "telnyx",
      provider_connection_id: "original-app",
      credential_id: "original-credential",
      credential_owner: :platform,
      credential_name: "telnyx",
      application_owner: :platform
    }

    plan =
      struct(ResolvedCallPlan,
        schema_version: Vxpipe.CallEngine.Flow.schema_version(),
        participants: %{"caller" => struct(Participant, telephony_service: reference)}
      )

    context.call
    |> Ecto.Changeset.change(
      state: :ended,
      resolved_plan: Vxpipe.Persistence.ResolvedPlanCodec.encode(plan)
    )
    |> Repo.update!()

    {:ok, provider} =
      ProviderContext.new(
        name: "telnyx",
        integration_id: "telnyx",
        operation_id: "carrier-leg",
        session_id: "carrier-session"
      )

    source = %{
      observation("identified-leg", "phone-attempt", 0, 1, :final)
      | capability: :telephony,
        provider: provider,
        measurement: nil
    }

    assert {:ok, _} = UsageStore.store_usage_observation(Repo, source)

    assert {:ok, {found, ^reference}} =
             UsageStore.fetch_telephony_billing_target(
               Repo,
               "telnyx",
               "carrier-leg",
               "carrier-session"
             )

    assert found.tenant_id == @tenant_key
    assert found.call_id == @call_id
    assert found.attempt_id == "phone-attempt"

    assert {:error, :usage_target_not_found} =
             UsageStore.fetch_telephony_billing_target(
               Repo,
               "telnyx",
               "carrier-leg",
               "other-session"
             )

    {:ok, measurement} =
      Measurement.new(
        component: "cost",
        quantity: "0.0106",
        unit: {:currency, "USD"},
        mode: :cumulative,
        status: :final,
        provenance: :provider_reported
      )

    cost = %{
      source
      | id: "cost-delivery",
        delivery_id: "cost-fingerprint",
        measurement: measurement,
        outcome: :unknown,
        source_sequence: nil
    }

    assert {:ok, stored} = UsageStore.store_usage_observation(Repo, cost)
    assert {:ok, ^stored} = UsageStore.store_usage_observation(Repo, cost)

    assert {:error, :usage_observation_conflict} =
             UsageStore.store_usage_observation(Repo, %{cost | delivery_id: "altered-payload"})

    assert {:ok, [amount]} = UsageStore.fetch_usage_amounts(Repo, @tenant_key, @call_id)
    assert amount.quantity == Decimal.new("0.0106")
    assert Repo.aggregate(UsageObservation, :count) == 2

    assert {:ok, _} =
             UsageStore.store_usage_observation(Repo, %{
               source
               | id: "ambiguous-leg",
                 attempt_id: "another-attempt"
             })

    assert {:error, :ambiguous_usage_target} =
             UsageStore.fetch_telephony_billing_target(
               Repo,
               "telnyx",
               "carrier-leg",
               "carrier-session"
             )
  end

  defp copy_amount(source, call_id, public_id) do
    fields = Map.from_struct(source) |> Map.merge(%{call_id: call_id, public_id: public_id})
    %UsageAmount{} |> UsageAmount.changeset(fields) |> Repo.insert!()
  end

  defp assert_usage(call, events, effective) do
    ids = Enum.map(events, & &1.id)

    facts =
      Repo.all(from(f in StoredCallFact, where: f.call_id == ^call.id, order_by: f.sequence))

    assert Enum.map(facts, &{&1.public_id, &1.kind}) == Enum.map(ids, &{&1, "usage_observed"})

    observations =
      Repo.all(from(o in UsageObservation, where: o.call_id == ^call.id, order_by: o.id))

    assert Enum.map(
             observations,
             &Vxpipe.Persistence.UsageObservationRecord.decode(&1, @tenant_key, @call_id)
           ) ==
             Enum.map(events, &{:ok, &1})

    amounts =
      Repo.all(from(a in UsageAmount, where: a.call_id == ^call.id, order_by: a.attempt_id))

    assert Enum.map(amounts, &Vxpipe.Persistence.UsageAmountRecord.decode/1) ==
             Enum.map(effective, &{:ok, expected_amount(&1)})
  end

  defp expected_amount(event) do
    measurement = event.measurement

    %Vxpipe.CallEngine.Usage.EffectiveAmount{
      attempt_id: event.attempt_id,
      capability: event.capability,
      provider: event.provider,
      attribution: event.attribution,
      component: measurement.component,
      unit: measurement.unit,
      quantity: measurement.quantity,
      mode: measurement.mode,
      status: measurement.status,
      provenance: measurement.provenance,
      included_in: measurement.included_in,
      observation_ids: [event.id]
    }
  end

  defp measure_usage_reads(fun) do
    ref = make_ref()
    event = [:vxpipe, :persistence, :repo, :query]
    :ok = :telemetry.attach(ref, event, &__MODULE__.observe_usage_query/4, {self(), ref})

    try do
      result = fun.()
      {result, count_reads(ref, %{observations: 0, amounts: 0})}
    after
      :telemetry.detach(ref)
    end
  end

  def observe_usage_query(
        _event,
        _measurements,
        %{source: source, result: {:ok, %{command: :select, num_rows: rows}}},
        {owner, ref}
      )
      when owner == self() and source in ["usage_observations", "usage_amounts"] do
    field = if source == "usage_observations", do: :observations, else: :amounts
    send(owner, {ref, field, rows})
  end

  def observe_usage_query(_event, _measurements, _metadata, _owner), do: :ok

  defp count_reads(ref, totals) do
    receive do
      {^ref, field, rows} -> count_reads(ref, Map.update!(totals, field, &(&1 + rows)))
    after
      0 -> totals
    end
  end

  defp measured_write(fact, options) do
    before = write_counts()
    assert :ok = EctoStorage.write(options, fact)

    Map.new(write_counts(), fn {key, {ins, upd, del}} ->
      {i, u, d} = Map.fetch!(before, key)
      {key, {ins - i, upd - u, del - d}}
    end)
  end

  # Count row changes within this test's sandbox transaction, including writes
  # that replace a row with identical content.
  defp write_counts do
    rows =
      Repo.query!("""
      SELECT n_tup_ins, n_tup_upd, n_tup_del
      FROM pg_stat_xact_user_tables
      WHERE relname IN ('call_facts','usage_amounts','usage_observations') AND schemaname = current_schema()
      ORDER BY relname
      """).rows

    [facts, amounts, observations] = Enum.map(rows, &List.to_tuple/1)
    %{facts: facts, amounts: amounts, observations: observations}
  end

  defp observation(id, attempt_id, quantity, source_sequence, status, options \\ []) do
    {:ok, provider} =
      ProviderContext.new(
        name: "provider-fixture",
        integration_id: "model-primary",
        model: "fixture-model",
        request_id: "provider-request-#{attempt_id}"
      )

    {:ok, attribution} =
      Attribution.new(
        room_id: @room_id,
        incarnation_id: @incarnation_id,
        participant_id: "participant-agent",
        activation_id: "activation-agent",
        turn_id: "turn-usage"
      )

    {:ok, measurement} =
      Measurement.new(
        component: Keyword.get(options, :component, "total_tokens"),
        unit: Keyword.get(options, :unit, :tokens),
        quantity: quantity,
        mode: Keyword.get(options, :mode, :cumulative),
        status: status,
        provenance: Keyword.get(options, :provenance, :provider_reported),
        included_in: Keyword.get(options, :included_in)
      )

    {:ok, observation} =
      Observation.new(
        id: id,
        source_sequence: source_sequence,
        tenant_id: @tenant_key,
        call_id: @call_id,
        attempt_id: attempt_id,
        capability: :model_inference,
        provider: provider,
        attribution: attribution,
        measurement: measurement,
        outcome: :succeeded,
        observed_at: DateTime.add(@observed_at, source_sequence, :second)
      )

    observation
  end

  defp engine_fact(observation, sequence) do
    attributes =
      Keyword.merge(
        [
          kind: :usage_observed,
          sequence: sequence,
          tenant_id: @tenant_key,
          call_id: @call_id,
          room_id: @room_id,
          incarnation_id: @incarnation_id,
          source_policy: %{"revision" => 1}
        ],
        ArchiveProjection.attributes(observation)
      )

    Fact.new!(attributes)
  end
end
