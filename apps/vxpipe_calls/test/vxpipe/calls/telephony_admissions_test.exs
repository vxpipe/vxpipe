defmodule Vxpipe.Calls.TelephonyAdmissionsTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Telephony.Event
  alias Vxpipe.Calls
  alias Vxpipe.Calls.{Administration, TelephonyAdmissionClaim}
  alias Vxpipe.Calls.TestMemoryRepository

  @now ~U[2026-09-11 10:10:00.000000Z]
  @started_at ~U[2026-09-11 10:10:01.000000Z]

  setup do
    repository = start_supervised!(TestMemoryRepository)

    options = [
      credential_repository: TestMemoryRepository.credential_repository(repository),
      flow_repository: TestMemoryRepository.flow_repository(repository),
      call_repository: TestMemoryRepository.call_repository(repository),
      registries: registries(),
      now: @now,
      actor_id_generator: fn -> "actor-phone-ingress" end,
      call_id_generator: fn -> "33333333-3333-4333-8333-333333333333" end,
      room_id_generator: fn -> "44444444-4444-4444-8444-444444444444" end
    ]

    assert {:ok, tenant, _issued} =
             Administration.bootstrap_tenant("Example tenant", [:admin], options)

    options =
      Keyword.put(
        options,
        :telephony_service_repository,
        Vxpipe.Calls.TestTelephonyServiceRepository.repository([tenant])
      )

    assert {:ok, draft} = Calls.save_flow(tenant.key, flow_input(), options)

    assert {:ok, published} =
             Calls.publish_flow(tenant.key, draft.flow_id, 1, options)

    %{tenant: tenant, options: options, published: published}
  end

  test "a carrier retry survives republication between route and revision reads", c do
    event = incoming_event()
    scope = {:tenant, c.tenant.key}
    id = c.published.flow_id
    {TestMemoryRepository, repo} = c.options[:flow_repository]

    claim = fn incoming, options ->
      Calls.claim_incoming_telephony(scope, "primary-phone", incoming, options)
    end

    assert {:ok, first} = claim.(event, c.options)
    assert first.call.flow_publication_version == 1
    [stale] = c.published.telephony_routes
    source = put_in(flow_input(), [:participants, "assistant", :prompt], "Next version.")

    assert {:ok, _} = Calls.save_flow(c.tenant.key, source, Keyword.put(c.options, :flow_id, id))
    assert {:ok, _} = Calls.publish_flow(c.tenant.key, id, 2, c.options)
    assert {:ok, latest} = Calls.publish_flow(c.tenant.key, id, 1, c.options)
    [current] = latest.telephony_routes
    assert current.flow_publication_version == 3

    retry = fn incoming, second, extra ->
      reads = :counters.new(1, [])

      resolve = fn ->
        :counters.add(reads, 1, 1)
        if :counters.get(reads, 1) == 1, do: stale, else: second
      end

      options = Keyword.put(c.options, :flow_repository, {__MODULE__, {repo, resolve}})
      result = claim.(incoming, Keyword.merge(options, extra))
      {result, :counters.get(reads, 1)}
    end

    assert {{:duplicate, ^first}, 2} = retry.(event, current, [])

    assert {{:duplicate, ^first}, 2} =
             retry.(%{event | provider_event_id: "new-delivery"}, current, [])

    assert {{:error, :telephony_leg_conflict}, 2} =
             retry.(%{event | provider_call_session_id: "other-session"}, current, [])

    assert {{:error, :flow_publication_changed}, 2} = retry.(event, stale, [])

    for extra <- [[diagnostic_profile: %{}], [expected_flow_publication_version: 1]] do
      assert {{:error, :flow_publication_changed}, 1} = retry.(event, current, extra)
    end

    for other <- [
          %{current | tenant_key: "another-tenant"},
          %{current | service: "another-service"},
          %{current | number: "+15550009999"}
        ] do
      assert {{:error, :route_unavailable}, 2} = retry.(event, other, [])
    end

    assert Agent.get(repo, &(map_size(&1.calls) == 1))
  end

  def resolve_telephony_route({_repo, resolve}, _scope, _service, _number), do: {:ok, resolve.()}

  def fetch_published_revision({repo, _resolve}, tenant, flow_id),
    do: TestMemoryRepository.fetch_published_revision(repo, tenant, flow_id)

  test "a superseded phone route cannot claim the event or the leg", context do
    %{tenant: tenant, options: options, published: published} = context
    source = put_in(flow_input(), [:participants, "assistant", :prompt], "Next version.")
    id = published.flow_id
    assert {:ok, next} = Calls.save_flow(tenant.key, source, Keyword.put(options, :flow_id, id))

    racing =
      Keyword.put(options, :call_id_generator, fn ->
        assert {:ok, _} = Calls.publish_flow(tenant.key, id, next.revision, options)
        Vxpipe.Calls.PublicId.uuid()
      end)

    event = incoming_event()
    scope = {:tenant, tenant.key}

    assert {:error, :flow_publication_changed} =
             Calls.claim_incoming_telephony(scope, "primary-phone", event, racing)

    assert {:ok, claim} = Calls.claim_incoming_telephony(scope, "primary-phone", event, options)
    assert claim.call.flow_revision == next.revision
    assert claim.call.flow_publication_version == 2
  end

  test "atomically claims one incoming provider leg for the pinned published flow",
       context do
    event = incoming_event()

    assert {:ok,
            %TelephonyAdmissionClaim{
              call: call,
              participant_ref: "caller",
              provider_event_id: "event-incoming-1",
              provider_call_leg_id: "call-leg-1"
            } = claim} =
             Calls.claim_incoming_telephony(
               {:tenant, context.tenant.key},
               "primary-phone",
               event,
               context.options
             )

    assert call.state == :admitting
    assert call.plan.transport == :telephony
    assert call.flow_revision == 1
    assert call.started_at == nil
    assert claim.participant_id == call.plan.participants["caller"].participant_id

    assert {:duplicate, duplicate} =
             Calls.claim_incoming_telephony(
               {:tenant, context.tenant.key},
               "primary-phone",
               event,
               context.options
             )

    assert duplicate.call.id == call.id

    assert {:ok, stored} = Calls.fetch_call(context.tenant.key, call.id, context.options)
    assert stored.id == call.id
    assert stored.state == :admitting
  end

  test "claims a Twilio leg without inventing a separate provider session identifier", context do
    assert {:ok,
            %TelephonyAdmissionClaim{
              provider: :twilio,
              provider_connection_id: "AC00000000000000000000000000000000",
              provider_call_control_id: "CA00000000000000000000000000000000",
              provider_call_leg_id: "CA00000000000000000000000000000000",
              provider_call_session_id: nil
            }} =
             Calls.claim_incoming_telephony(
               {:tenant, context.tenant.key},
               "primary-phone",
               twilio_incoming_event(),
               Keyword.put(
                 context.options,
                 :telephony_service_repository,
                 Vxpipe.Calls.TestTelephonyServiceRepository.repository(
                   [context.tenant],
                   "twilio"
                 )
               )
             )
  end

  test "fails closed when an event identifier and provider leg disagree", context do
    assert {:ok, _claim} =
             Calls.claim_incoming_telephony(
               {:tenant, context.tenant.key},
               "primary-phone",
               incoming_event(),
               context.options
             )

    conflicting = %{incoming_event() | provider_call_leg_id: "call-leg-other"}

    assert {:error, :telephony_leg_conflict} =
             Calls.claim_incoming_telephony(
               {:tenant, context.tenant.key},
               "primary-phone",
               conflicting,
               context.options
             )
  end

  test "does not claim an unpublished or mismatched destination", context do
    assert {:error, :route_unavailable} =
             Calls.claim_incoming_telephony(
               {:tenant, context.tenant.key},
               "primary-phone",
               %{incoming_event() | to: "+15550009999"},
               context.options
             )
  end

  test "projects live room ownership onto the exact provider-leg claim", context do
    assert {:ok, claim} =
             Calls.claim_incoming_telephony(
               {:tenant, context.tenant.key},
               "primary-phone",
               incoming_event(),
               context.options
             )

    assert {:ok, started_claim} =
             Calls.mark_incoming_telephony_started(
               claim,
               "rinc-phone-1",
               @started_at,
               context.options
             )

    assert started_claim.call.state == :running
    assert started_claim.call.incarnation_id == "rinc-phone-1"
    assert started_claim.call.started_at == @started_at

    assert {:duplicate, duplicate} =
             Calls.claim_incoming_telephony(
               {:tenant, context.tenant.key},
               "primary-phone",
               incoming_event(),
               context.options
             )

    assert duplicate.call.state == :running
    assert duplicate.call.incarnation_id == "rinc-phone-1"
  end

  test "records a pre-live room startup failure without a start timestamp", context do
    assert {:ok, claim} =
             Calls.claim_incoming_telephony(
               {:tenant, context.tenant.key},
               "primary-phone",
               incoming_event(),
               context.options
             )

    assert {:ok, failed_claim} =
             Calls.mark_incoming_telephony_failed(
               claim,
               :room_start_failed,
               context.options
             )

    assert failed_claim.call.state == :failed
    assert failed_claim.call.started_at == nil
    assert failed_claim.call.ended_at == @now
    assert failed_claim.call.terminal_reason == :room_start_failed
  end

  defp incoming_event do
    %Event{
      kind: :incoming,
      provider: :telnyx,
      provider_event_id: "event-incoming-1",
      provider_connection_id: "connection-1",
      provider_call_control_id: "call-control-1",
      provider_call_leg_id: "call-leg-1",
      provider_call_session_id: "call-session-1",
      occurred_at: ~U[2026-09-11 10:09:59.000000Z],
      from: "+15550001001",
      to: "+15550001000"
    }
  end

  defp twilio_incoming_event do
    %Event{
      kind: :incoming,
      provider: :twilio,
      provider_event_id: "CA00000000000000000000000000000000:incoming",
      provider_connection_id: "AC00000000000000000000000000000000",
      provider_call_control_id: "CA00000000000000000000000000000000",
      provider_call_leg_id: "CA00000000000000000000000000000000",
      provider_call_session_id: nil,
      occurred_at: ~U[2026-09-11 10:09:59.000000Z],
      from: "+15550001001",
      to: "+15550001000"
    }
  end

  defp registries do
    %{
      host_tools: %{}
    }
  end

  defp flow_input do
    %{
      schema_version: "20261128.01",
      name: "Inbound phone",
      incoming_call: %{caller: "caller", handled_by: "assistant"},
      defaults: %{
        model_type: "llm",
        capabilities: %{
          llm: %{provider: "fixture", model: "test"},
          text_to_speech: %{provider: "morse_code", model: "morse"},
          speech_to_text: %{provider: "morse_code", model: "morse"}
        }
      },
      participants: %{
        "caller" => %{
          type: "human",
          connection: %{
            service: "primary-phone",
            mode: "receive",
            admission: "start_call",
            number: "+15550001000"
          }
        },
        "assistant" => %{
          type: "agent",
          prompt: "Help the caller.",
          first_message: %{mode: "wait_for_input"},
          tools: %{},
          transfers: []
        }
      }
    }
  end
end
