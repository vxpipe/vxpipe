defmodule Vxpipe.Persistence.UsageStoreTest do
  use Vxpipe.Persistence.DataCase, async: false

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
    Flow,
    FlowRevision,
    Tenant,
    UsageAmount,
    UsageObservation
  }

  alias Vxpipe.Persistence.Schema.CallFact, as: StoredCallFact

  @tenant_key "USAGEPROJECTION1"
  @call_id "11111111-2222-4333-8444-555555555555"
  @room_id "66666666-7777-4888-8999-000000000000"
  @incarnation_id "rinc-usage-persistence"
  @observed_at ~U[2026-09-12 09:00:00.000000Z]

  setup do
    call = insert_running_call()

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
        mode: :cumulative,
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

  defp insert_running_call do
    tenant =
      %Tenant{}
      |> Tenant.changeset(%{key: @tenant_key, name: "Usage projection tenant"})
      |> Repo.insert!()

    flow =
      %Flow{}
      |> Flow.changeset(%{tenant_id: tenant.id})
      |> Repo.insert!()

    revision =
      %FlowRevision{}
      |> FlowRevision.changeset(%{
        flow_id: flow.id,
        revision: 1,
        schema_version: "20260912.01",
        source: %{},
        source_digest: String.duplicate("a", 64),
        compiled_metadata: %{},
        validation_errors: []
      })
      |> Repo.insert!()

    %Call{}
    |> Call.changeset(%{
      public_id: @call_id,
      tenant_id: tenant.id,
      flow_revision_id: revision.id,
      participant_routes: %{},
      entry_caller: "caller",
      entry_receiver: "assistant",
      initial_variables: %{},
      resolved_plan: :erlang.term_to_binary(%{}),
      plan_digest: :crypto.hash(:sha256, "usage-plan"),
      state: :running,
      room_id: @room_id,
      incarnation_id: @incarnation_id,
      created_at: @observed_at,
      started_at: @observed_at
    })
    |> Repo.insert!()
  end
end
