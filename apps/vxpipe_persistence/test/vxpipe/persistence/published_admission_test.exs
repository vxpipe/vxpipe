defmodule Vxpipe.Persistence.PublishedAdmissionTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox

  alias Vxpipe.CallEngine.Telephony.Event
  alias Vxpipe.Calls
  alias Vxpipe.Calls.{Administration, PublicId, TestTelephonyServiceRepository}
  alias Vxpipe.Persistence.{FlowStore, CallStore, CredentialStore, Repo}
  alias Vxpipe.Persistence.Schema.{Call, JoinToken, TelephonyLeg, Tenant}

  @published_at ~U[2026-12-30 11:15:00.000000Z]
  setup context do
    owner = Sandbox.start_owner!(Repo, sandbox: !context[:independent])
    on_exit(fn -> Sandbox.stop_owner(owner) end)

    options = [
      credential_repository: {CredentialStore, Repo},
      flow_repository: {FlowStore, Repo},
      call_repository: {CallStore, Repo},
      provider_credential_repository: {__MODULE__, :inventory},
      registries: %{host_tools: %{}}
    ]

    {:ok, tenant, key} = Administration.bootstrap_tenant("Publication race", [:calls], options)

    if context[:independent] do
      on_exit(fn ->
        Sandbox.unboxed_run(Repo, fn -> Repo.delete!(Repo.get_by!(Tenant, key: tenant.key)) end)
      end)
    end

    {:ok, actor} = Calls.authenticate(tenant.key, key.secret, :calls, options)

    options =
      Keyword.put(
        options,
        :telephony_service_repository,
        TestTelephonyServiceRepository.repository([tenant])
      )

    assert {:ok, draft} = Calls.save_flow(tenant.key, source(context[:phone]), options)
    assert draft.validation_errors == []

    publish = fn policy ->
      FlowStore.publish_revision(Repo, tenant.key, draft.flow_id, 1, @published_at, policy)
    end

    assert {:ok, legacy} = publish.(:legacy)

    racing =
      Keyword.put(options, :call_id_generator, fn ->
        assert {:ok, %{publication: %{version: 2}}} = publish.(:selected)
        PublicId.uuid()
      end)

    %{
      tenant: tenant.key,
      actor: actor,
      options: options,
      legacy: legacy,
      publish: publish,
      racing: racing
    }
  end

  test "only the executable plan for the selected tenant, Flow and revision can be inserted", c do
    assert {:ok, original} =
             Calls.PreparedCallFactory.build_published(c.legacy, %{}, :web, c.options)

    opts = Keyword.put(c.options, :flow_id, c.legacy.flow_id)
    source = put_in(source(false), [:participants, "assistant", :prompt], "Changed.")
    assert {:ok, draft} = Calls.save_flow(c.tenant, source, opts)

    assert {:ok, current} =
             FlowStore.publish_revision(Repo, c.tenant, draft.flow_id, 2, @published_at, :legacy)

    swapped = %{
      original
      | flow_revision: current.revision,
        flow_publication_version: current.publication.version
    }

    assert {:error, :flow_publication_changed} =
             CallStore.claim_call(Repo, swapped, fn -> {:ok, :authorized} end)

    assert {:ok, prepared} =
             Calls.PreparedCallFactory.build_published(current, %{}, :web, c.options)

    for wrong <- [%{prepared.plan | tenant_id: "other"}, %{prepared.plan | flow_id: "other"}] do
      assert {:error, :flow_publication_changed} =
               CallStore.claim_call(Repo, %{prepared | plan: wrong}, fn -> {:ok, :authorized} end)
    end

    assert Repo.aggregate(Call, :count) == 0
    assert {:ok, _} = CallStore.claim_call(Repo, prepared, fn -> {:ok, :authorized} end)
  end

  test "a rejected publication leaves the previous route and caller policy usable", c do
    [route] = c.legacy.routes
    id = c.legacy.flow_id

    incomplete =
      source(false)
      |> update_in([:defaults, :capabilities], &Map.delete(&1, :speech_to_text))
      |> put_in([:participants, "assistant", :transfers], ["billing"])
      |> put_in([:participants, "billing"], %{
        type: "agent",
        model_type: "llm",
        prompt: "Help with billing.",
        capabilities: %{text_to_speech: %{provider: "morse_code", model: "morse"}}
      })

    assert {:ok, %{revision: 2, validation_errors: [issue]}} =
             Calls.save_flow(c.tenant, incomplete, Keyword.put(c.options, :flow_id, id))

    assert %{
             "code" => "missing_model_selection",
             "details" => %{"path" => ~w(defaults capabilities speech_to_text)}
           } = issue

    assert {:error, {:flow_not_publishable, [^issue]}} =
             Calls.publish_flow(c.tenant, id, 2, c.options)

    assert {:ok, call, _} = Calls.prepare_call(c.actor, route.key, %{}, c.options)
    assert call.flow_revision == 1
    assert call.flow_publication_version == 1
    assert is_nil(call.plan.transcript_policy)
    assert is_nil(call.plan.transcript_sources)
  end

  test "published calls retain their original source and a private preview follows the new policy",
       c do
    [route] = c.legacy.routes
    id = c.legacy.flow_id
    assert {:ok, before} = Calls.fetch_flow(c.tenant, id, 1, c.options)
    assert before.publication.unpublished_changes
    assert {:ok, old, token} = Calls.prepare_call(c.actor, route.key, %{}, c.options)
    assert old.plan.transcript_sources == nil
    assert old.flow_publication_version == 1

    preview_actor = %Vxpipe.Identity.Principal{
      user_public_id: PublicId.uuid(),
      session_public_id: nil,
      credential_kind: :oauth,
      oauth_grant_public_id: PublicId.uuid(),
      account_kind: :admin,
      grants: MapSet.new(~w(flows.read calls.read calls.write diagnostics.read)),
      assigned_tenants: %{c.tenant => :read_write},
      delegation: %{
        assigned_tenants: %{c.tenant => :read_write},
        all_tenant_actions: MapSet.new()
      }
    }

    assert {:ok, preview} = Calls.FlowPreview.prepare(preview_actor, c.tenant, id, 1, c.options)
    assert preview.plan.transcript_sources.caller == :human_stt
    assert preview.plan.diagnostic

    assert {:ok, %{publication: %{version: 1, transcript_policy: nil}}} =
             FlowStore.fetch_published_revision(Repo, c.tenant, id)

    assert {:ok, selected} = Calls.publish_flow(c.tenant, id, 1, c.options)
    assert selected.revision == 1
    assert selected.publication.version == 2
    assert selected.source_digest == c.legacy.source_digest
    refute selected.publication.unpublished_changes
    assert {:ok, repeat} = Calls.publish_flow(c.tenant, id, 1, c.options)
    assert repeat.publication == selected.publication
    assert repeat.routes == selected.routes

    assert {:ok, new, _} = Calls.prepare_call(c.actor, route.key, %{}, c.options)
    assert new.flow_publication_version == 2
    assert new.plan.transcript_sources.caller == :human_stt

    assert preview.plan.transcript_sources == new.plan.transcript_sources

    assert {:ok, %{publication: %{version: 2}}} = Calls.publish_flow(c.tenant, id, 1, c.options)
    changed = put_in(source(false), [:participants, "assistant", :prompt], "Next version.")

    assert {:ok, %{revision: 2}} =
             Calls.save_flow(c.tenant, changed, Keyword.put(c.options, :flow_id, id))

    assert {:error, :publication_downgrade} =
             FlowStore.publish_revision(Repo, c.tenant, id, 2, DateTime.utc_now(), :legacy)

    assert {:ok, %{publication: %{version: 2}}} =
             FlowStore.fetch_published_revision(Repo, c.tenant, id)

    assert {:ok, ^new} = Calls.fetch_call(c.tenant, new.id, c.options)
    scope = %{tenant_key: c.tenant, call_id: old.id, participant_key: route.key}
    assert {:ok, claim} = Calls.claim_join_token(token.secret, scope, c.options)
    assert claim.call.plan == old.plan
    assert claim.call.plan_digest == old.plan_digest
  end

  @tag :independent
  test "an admission waiting for a publisher checks the committed version after acquiring the lock",
       c do
    supervisor = start_supervised!(Task.Supervisor)
    publisher = self()

    assert {:ok, waiter} =
             Repo.transaction(fn ->
               assert {:ok, %{publication: %{version: 2}}} = c.publish.(:selected)

               waiter =
                 Task.Supervisor.async_nolink(supervisor, fn ->
                   Sandbox.unboxed_run(Repo, fn ->
                     %{rows: [[connection]]} = Repo.query!("SELECT pg_backend_pid()")
                     send(publisher, {:admitting, connection})

                     Calls.claim_call(
                       c.actor,
                       c.tenant,
                       c.legacy.flow_id,
                       %{},
                       nil,
                       "blocked",
                       c.options
                     )
                   end)
                 end)

               assert_receive {:admitting, connection}, 5_000

               await_publication_lock(
                 connection,
                 waiter.ref,
                 System.monotonic_time(:millisecond) + 5_000
               )

               waiter
             end)

    assert {:error, :flow_publication_changed} = Task.await(waiter, 5_000)
    assert Repo.aggregate(Call, :count) == 0

    assert {:ok, %{flow_publication_version: 2}} =
             Calls.claim_call(c.actor, c.tenant, c.legacy.flow_id, %{}, nil, "blocked", c.options)
  end

  defp await_publication_lock(connection, ref, deadline) do
    case Repo.query!("SELECT pg_backend_pid() = ANY(pg_blocking_pids($1))", [connection]) do
      %{rows: [[true]]} ->
        :ok

      _ ->
        assert System.monotonic_time(:millisecond) < deadline

        receive do
          {^ref, _} -> flunk("Admission bypassed the publication lock")
        after
          5 -> await_publication_lock(connection, ref, deadline)
        end
    end
  end

  test "same-revision republish during web preparation inserts neither a call nor a token", c do
    [route] = c.legacy.routes

    assert {:error, :flow_publication_changed} =
             Calls.prepare_call(c.actor, route.key, %{}, c.racing)

    assert Repo.aggregate(Call, :count) == 0
    assert Repo.aggregate(JoinToken, :count) == 0

    assert {:ok, call, _} = Calls.prepare_call(c.actor, route.key, %{}, c.options)
    assert call.flow_publication_version == 2
    assert call.plan.transcript_sources.caller == :human_stt
    assert {:ok, stored} = Calls.fetch_call(c.tenant, call.id, c.options)
    assert stored.flow_publication_version == 2
    assert stored.plan_digest == call.plan_digest
    assert stored.plan == call.plan
  end

  @tag :phone
  test "same-revision republish leaves the carrier leg available to the new publication", c do
    claim = fn opts ->
      Calls.claim_incoming_telephony({:tenant, c.tenant}, "primary-phone", event(), opts)
    end

    assert {:error, :flow_publication_changed} = claim.(c.racing)
    assert Repo.aggregate(Call, :count) == 0
    assert Repo.aggregate(TelephonyLeg, :count) == 0
    assert {:ok, claim} = claim.(c.options)
    assert claim.call.flow_publication_version == 2
    assert claim.call.plan.transcript_sources.caller == :human_stt
    assert Repo.aggregate(TelephonyLeg, :count) == 1
  end

  test "a rejected publication snapshot does not consume an idempotency key", c do
    request = fn opts ->
      Calls.claim_call(c.actor, c.tenant, c.legacy.flow_id, %{}, nil, "publication-race", opts)
    end

    assert {:error, :flow_publication_changed} = request.(c.racing)
    assert {:ok, call} = request.(c.options)
    assert call.flow_publication_version == 2
    assert call.plan.transcript_sources.caller == :human_stt
    assert {:duplicate, ^call} = request.(c.options)
  end

  test "a legacy plan, its bytes and its join token survive a new version of the same revision",
       c do
    [route] = c.legacy.routes
    assert {:ok, first, token} = Calls.prepare_call(c.actor, route.key, %{}, c.options)
    assert first.flow_publication_version == 1
    assert is_nil(first.plan.transcript_policy)
    row = Repo.get_by!(Call, public_id: first.id)
    assert {:ok, _} = c.publish.(:selected)
    assert {:ok, prior} = Calls.fetch_call(c.tenant, first.id, c.options)
    assert prior.plan == first.plan
    assert prior.flow_publication_version == 1
    assert prior.plan_digest == first.plan_digest
    assert Repo.get!(Call, row.id).resolved_plan == row.resolved_plan

    # A row prepared before publication versions were recorded remains readable.
    Repo.query!("UPDATE calls SET flow_publication_version = NULL WHERE id = $1", [row.id])
    assert {:ok, historical} = Calls.fetch_call(c.tenant, first.id, c.options)
    assert historical.flow_publication_version == nil
    assert historical.plan == first.plan
    scope = %{tenant_key: c.tenant, call_id: first.id, participant_key: route.key}
    assert {:ok, admitted} = Calls.claim_join_token(token.secret, scope, c.options)
    assert admitted.call.plan_digest == first.plan_digest
  end

  test "an unversioned draft cannot be used to store a new call", c do
    assert {:ok, draft} = Calls.PreparedCallFactory.build(c.legacy, %{}, :web, c.options)
    assert is_nil(draft.flow_publication_version)

    assert {:error, :flow_publication_changed} =
             CallStore.claim_call(Repo, draft, fn -> {:ok, :authorized} end)

    assert Repo.aggregate(Call, :count) == 0
    assert Repo.aggregate(JoinToken, :count) == 0
  end

  test "a stale idempotent contender replays the original winner only for the same digest", c do
    assert {:ok, winner} =
             Calls.claim_call(c.actor, c.tenant, c.legacy.flow_id, %{}, nil, "winner", c.options)

    assert {:ok, %{publication: %{version: 2}}} = c.publish.(:selected)
    stale = %{winner | id: PublicId.uuid(), room_id: PublicId.uuid()}
    store = fn call -> CallStore.claim_call(Repo, call, fn -> {:ok, :authorized} end) end

    assert {:duplicate, ^winner} = store.(stale)
    assert winner.flow_publication_version == 1
    assert is_nil(winner.plan.transcript_policy)

    assert {:error, :idempotency_conflict} =
             store.(%{stale | idempotency_digest: :crypto.hash(:sha256, "other")})

    assert {:error, :flow_publication_changed} = store.(%{stale | idempotency_key: "fresh"})

    assert {:error, :invalid_publication} =
             store.(%{stale | idempotency_key: "fresh", flow_publication_version: 2})

    assert Repo.aggregate(Call, :count) == 1
  end

  @tag :phone
  @tag :independent
  test "a carrier retry recovers the first leg if its version changes during authorization", c do
    supervisor = start_supervised!(Task.Supervisor)

    claim = fn opts ->
      Calls.claim_incoming_telephony({:tenant, c.tenant}, "primary-phone", event(), opts)
    end

    # Insert another request on a second connection after the first leg lookup.
    authorize = fn ->
      assert Repo.in_transaction?()

      winner =
        Task.Supervisor.async_nolink(supervisor, fn ->
          Sandbox.unboxed_run(Repo, fn ->
            assert {:ok, first} = claim.(c.options)
            assert {:ok, %{publication: %{version: 2}}} = c.publish.(:selected)
            first
          end)
        end)

      send(self(), {:winner, Task.await(winner, 10_000)})
    end

    opts = Keyword.put(c.options, :provider_credential_repository, {__MODULE__, authorize})
    assert {:duplicate, duplicate} = claim.(opts)
    assert_received {:winner, first}
    assert duplicate.call.id == first.call.id
    assert duplicate.call.flow_publication_version == 1
    assert duplicate.call.plan == first.call.plan
    assert Repo.aggregate(TelephonyLeg, :count) == 1
    assert Repo.aggregate(Call, :count) == 1
  end

  def resolve(_context, tenant, provider, "default") do
    {:ok,
     %Calls.ResolvedProviderCredential{
       credential: %Calls.ProviderCredential{
         id: "11111111-1111-4111-8111-111111111111",
         tenant_key: tenant,
         provider: provider,
         name: "default",
         auth_kind: "api_key"
       },
       payload: %{"api_key" => "offline"}
     }}
  end

  def with_active(authorize, _tenant, _requirements, operation) when is_function(authorize, 0) do
    authorize.()
    operation.()
  end

  def with_active(:inventory, _tenant, _requirements, operation), do: operation.()

  defp source(phone) do
    connection =
      if phone,
        do: %{
          service: "primary-phone",
          mode: "receive",
          admission: "start_call",
          number: "+15550001000"
        },
        else: %{service: "web", mode: "receive", admission: "start_call"}

    %{
      schema_version: "20261128.01",
      name: "Published admission",
      incoming_call: %{caller: "caller", handled_by: "assistant"},
      defaults: %{
        model_type: "speech_to_speech",
        capabilities: %{
          speech_to_text: %{provider: "morse_code", model: "morse"},
          llm: %{provider: "fixture", model: "test"},
          speech_to_speech: %{
            provider: "fish_audio",
            model: "live-3",
            options: %{voice: "1c8ce946e6c847e6a3b32a88cce2a1e4"}
          }
        }
      },
      participants: %{
        "caller" => %{type: "human", connection: connection},
        "assistant" => %{type: "agent", prompt: "Help.", first_message: %{mode: "wait_for_input"}}
      }
    }
  end

  defp event do
    %Event{
      kind: :incoming,
      provider: :telnyx,
      provider_event_id: "incoming-1",
      provider_connection_id: "connection-1",
      provider_call_control_id: "control-1",
      provider_call_leg_id: "leg-1",
      provider_call_session_id: "session-1",
      occurred_at: @published_at,
      from: "+15550001001",
      to: "+15550001000"
    }
  end
end
