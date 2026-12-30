defmodule Vxpipe.Calls.Dialer.DraftTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.{Flow, TestOpeningAudioFetcher}
  alias Vxpipe.CallEngine.OpeningAudio.{AssetCache, Download}

  alias Vxpipe.Calls.{
    Administration,
    Flows,
    PublicId,
    TestMemoryRepository,
    TestTelephonyServiceRepository
  }

  alias Vxpipe.Calls.Dialer.{Draft, Inspection}
  alias Vxpipe.Identity.Principal

  setup do
    store = start_supervised!(TestMemoryRepository)

    options = [
      credential_repository: TestMemoryRepository.credential_repository(store),
      flow_repository: TestMemoryRepository.flow_repository(store),
      registries: %{host_tools: %{}}
    ]

    {:ok, tenant, _} = Administration.bootstrap_tenant("Editor", [:admin], options)

    actor = %Principal{
      user_public_id: PublicId.uuid(),
      session_public_id: PublicId.uuid(),
      account_kind: :member,
      grants: MapSet.new(~w(flows.read flows.write)),
      assigned_tenants: %{tenant.key => :read_write},
      all_tenant_actions: MapSet.new()
    }

    source = %{
      name: "Reception",
      schema_version: Flow.schema_version(),
      incoming_call: %{caller: "visitor", handled_by: "agent"},
      limits: %{max_duration_ms: 600_000},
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
    %{actor: actor, tenant: tenant.key, id: saved.flow_id, options: options, source: source}
  end

  test "a private dialer call and its retained metadata keep only stable transcript sources",
       ctx do
    speech = %{provider: "morse_code", model: "morse"}

    source =
      ctx.source
      |> put_in([:defaults, :model_type], "speech_to_speech")
      |> put_in([:defaults, :capabilities, :speech_to_speech], speech)

    assert {:ok, saved} = Flows.save(ctx.tenant, source, ctx.options)
    options = Keyword.put(ctx.options, :transcript_policy, :legacy)
    assert {:ok, check} = Draft.check(ctx.actor, ctx.tenant, saved.flow_id, 1, options)
    assert {:ok, call} = Draft.build(ctx.actor, check, options)
    assert is_nil(call.flow_publication_version)
    assert call.plan.transcript_policy == :selected
    assert call.plan.transcript_sources.caller == :human_stt
    assert call.plan.transcript_sources.outputs == %{"agent" => :sts}
    assert call.plan.origin == :flow_editor_dialer
    refute call.plan.media_policy.record_audio
    assert {:ok, retained} = Inspection.capture(call.plan)
    assert retained.transcript_sources == call.plan.transcript_sources
    assert retained.transcript_policy == :selected
    enriched = Map.put(call.plan.transcript_sources, :private, "runtime-only")
    assert {:ok, filtered} = Inspection.capture(%{call.plan | transcript_sources: enriched})
    refute :erlang.term_to_binary(filtered) =~ "runtime-only"
    assert {:ok, second} = Draft.build(ctx.actor, check, options)
    refute second.plan.call_id == call.plan.call_id
    assert second.plan.transcript_sources == call.plan.transcript_sources
    {_, repo} = ctx.options[:flow_repository]

    assert {:error, :flow_not_published} =
             TestMemoryRepository.fetch_published_revision(repo, ctx.tenant, saved.flow_id)

    assert Agent.get(repo, &(map_size(&1.calls) == 0 and map_size(&1.tokens) == 0))
  end

  test "an issue added without a new revision invalidates a check during preparation", ctx do
    {_, repository} = ctx.options[:flow_repository]

    options =
      Keyword.put(ctx.options, :call_id_generator, fn ->
        assert :ok =
                 TestMemoryRepository.update_validation_errors(
                   repository,
                   ctx.tenant,
                   ctx.id,
                   1,
                   [%{"code" => "invalid"}]
                 )

        PublicId.uuid()
      end)

    assert {:error, :invalid_draft} = Draft.check(ctx.actor, ctx.tenant, ctx.id, 1, options)
  end

  test "a draft superseded during readiness checks is stale before microphone permission", ctx do
    assert {:error, :stale_revision} =
             Draft.check(ctx.actor, ctx.tenant, ctx.id, 1, save_during_compilation(ctx))
  end

  test "a draft superseded during admission cannot produce a private call", ctx do
    assert {:ok, check} = Draft.check(ctx.actor, ctx.tenant, ctx.id, 1, ctx.options)
    assert {:error, :stale_revision} = Draft.build(ctx.actor, check, save_during_compilation(ctx))
  end

  defp save_during_compilation(ctx) do
    Keyword.put(ctx.options, :call_id_generator, fn ->
      assert {:ok, %{revision: 2}} =
               Flows.save(ctx.tenant, ctx.source, Keyword.put(ctx.options, :flow_id, ctx.id))

      PublicId.uuid()
    end)
  end

  test "an editor checks a clean unpublished draft, revalidates it and keeps its limits", ctx do
    assert {:ok, check} = Draft.check(ctx.actor, ctx.tenant, ctx.id, 1, ctx.options)
    assert {:ok, call} = Draft.build(ctx.actor, check, ctx.options)
    assert call.plan.origin == :flow_editor_dialer
    refute call.plan.diagnostic
    assert call.plan.max_duration_ms == 600_000
    refute call.plan.media_policy.record_audio
    assert call.plan.transport == :web
    assert call.entry_caller == "visitor"
    assert call.caller_id_number == nil
    assert call.initial_variables == %{}
    assert {:ok, again} = Draft.build(ctx.actor, check, ctx.options)
    refute again.id == call.id

    assert {:ok, _} =
             Flows.save(ctx.tenant, ctx.source, Keyword.put(ctx.options, :flow_id, ctx.id))

    assert {:error, :stale_revision} = Draft.build(ctx.actor, check, ctx.options)
    assert {:error, :stale_revision} = Draft.check(ctx.actor, ctx.tenant, ctx.id, 1, ctx.options)
  end

  test "a retained dialer result can describe the caller and models without retaining runtime bindings",
       ctx do
    {:ok, check} = Draft.check(ctx.actor, ctx.tenant, ctx.id, 1, ctx.options)
    {:ok, call} = Draft.build(ctx.actor, check, ctx.options)
    plan = call.plan

    private = %{
      plan
      | credential_bindings: "runtime-only",
        data_requests: %{"agent" => "runtime-only"},
        wait_sound_assets: "runtime-only"
    }

    participant = Map.fetch!(private.participants, "agent")

    participant = %{
      participant
      | tools: %{"lookup" => "runtime-only"},
        briefing_template: "runtime-only",
        opening: "runtime-only"
    }

    participant =
      put_in(participant.capabilities.llm.provider_options, %{"value" => "runtime-only"})

    sources = %Vxpipe.CallEngine.ResolvedCallPlan.TranscriptSources{
      entry_caller: plan.entry_caller,
      caller: :human_stt,
      outputs: %{}
    }

    private = %{
      private
      | participants: Map.put(private.participants, "agent", participant),
        transcript_policy: :selected,
        transcript_sources: %{sources | outputs: %{"unknown" => "runtime-only"}}
    }

    assert {:ok, metadata} = Inspection.capture(private)
    refute String.contains?(:erlang.term_to_binary(metadata), "runtime-only")
    assert metadata.entry_caller == "visitor"
    assert metadata.transcript_sources == sources
    assert Map.fetch!(metadata.participants, "agent").capabilities.llm.model == "test"
    assert Map.keys(Map.fetch!(metadata.participants, "agent").tools) == ["lookup"]
    assert {:error, :not_found} = Inspection.capture(%{plan | origin: nil})
  end

  test "save authority and the same browser session are required even after a check", ctx do
    assert {:ok, check} = Draft.check(ctx.actor, ctx.tenant, ctx.id, 1, ctx.options)

    for actor <- [
          %{ctx.actor | grants: MapSet.new(~w(flows.read calls.read calls.write))},
          %{ctx.actor | assigned_tenants: %{ctx.tenant => :read}},
          %{ctx.actor | assigned_tenants: %{}},
          %{ctx.actor | credential_kind: :oauth},
          %{ctx.actor | session_public_id: nil}
        ] do
      assert {:error, :forbidden} = Draft.check(actor, ctx.tenant, ctx.id, 1, ctx.options)
      assert {:error, :forbidden} = Draft.build(actor, check, ctx.options)
    end

    assert {:error, :forbidden} =
             Draft.build(%{ctx.actor | session_public_id: PublicId.uuid()}, check, ctx.options)
  end

  defdelegate definition(), to: Vxpipe.CallEngine.Tool.DelayedReport
  defdelegate execute(args, context), to: Vxpipe.CallEngine.Tool.DelayedReport

  test "changing the registered implementation of a host tool invalidates the check", ctx do
    name = "prepare_background_report"

    source =
      put_in(ctx.source, [:participants, "agent", :tools], %{name => %{type: "host", tool: name}})

    options =
      Keyword.put(ctx.options, :registries, %{
        host_tools: %{name => Vxpipe.CallEngine.Tool.DelayedReport}
      })

    {:ok, saved} = Flows.save(ctx.tenant, source, options)
    assert {:ok, check} = Draft.check(ctx.actor, ctx.tenant, saved.flow_id, 1, options)
    changed = Keyword.put(options, :registries, %{host_tools: %{name => __MODULE__}})
    assert {:error, :stale_bindings} = Draft.build(ctx.actor, check, changed)
  end

  test "the same platform service policy applies to saving, checking and starting", ctx do
    {repo, services} = TestTelephonyServiceRepository.repository([%{key: ctx.tenant}])

    services =
      update_in(
        services[{ctx.tenant, "primary-phone"}].credential.credential,
        &%{&1 | owner: :platform, tenant_key: nil, name: "telnyx"}
      )

    services =
      update_in(
        services[{ctx.tenant, "primary-phone"}].service,
        &%{&1 | credential_owner: :platform, credential_name: "telnyx"}
      )

    key = {ctx.tenant, "primary-phone"}

    services =
      put_in(services[key].credential.payload["public_key"], services[key].service.public_key)

    options = Keyword.put(ctx.options, :telephony_service_repository, {repo, services})

    source =
      put_in(ctx.source, [:participants, "visitor", :connection], %{
        service: "primary-phone",
        mode: "receive",
        admission: "start_call",
        number: "+15550001000"
      })

    {:ok, saved} = Flows.save(ctx.tenant, source, options)
    privileged = %{ctx.actor | grants: MapSet.put(ctx.actor.grants, "platform_services.read")}
    assert {:ok, check} = Draft.check(privileged, ctx.tenant, saved.flow_id, 1, options)
    assert {:ok, _} = Draft.build(privileged, check, options)

    assert {:error, %{code: :provider_service_forbidden}} =
             Draft.check(ctx.actor, ctx.tenant, saved.flow_id, 1, options)

    assert {:error, %{code: :provider_service_forbidden}} = Draft.build(ctx.actor, check, options)
  end

  test "staff and caller ID inventory stay pinned while only the caller's media is replaced",
       ctx do
    notify = self()

    options =
      Keyword.merge(ctx.options,
        telephony_service_repository:
          TestTelephonyServiceRepository.repository([%{key: ctx.tenant}]),
        number_reader: fn _, %{search: n} ->
          send(notify, {:inventory, n})
          {:ok, %{numbers: [%{number: n}], next_page: nil}}
        end
      )

    source =
      ctx.source
      |> put_in([:participants, "visitor", :connection], %{
        service: "primary-phone",
        mode: "receive",
        admission: "start_call",
        number: "+15550001000"
      })
      |> put_in([:participants, "agent", :transfers], ["staff"])
      |> put_in([:participants, "staff"], %{
        type: "human",
        connection: %{
          service: "primary-phone",
          mode: "dial",
          admission: "transfer",
          number: "+15550001001",
          caller_id: %{type: "incoming_number"}
        }
      })
      |> Map.put(:call_variables, %{
        sections: %{
          "caller" => %{
            schema: %{type: "object", properties: %{"phone_number" => %{type: "string"}}}
          }
        }
      })

    assert {:ok, stored} = Flows.save(ctx.tenant, source, options)
    assert stored.validation_errors == []
    assert_received {:inventory, "+15550001000"}
    assert {:ok, check} = Draft.check(ctx.actor, ctx.tenant, stored.flow_id, 1, options)
    refute_received {:inventory, _}
    assert {:ok, call} = Draft.build(ctx.actor, check, options)
    assert_received {:inventory, "+15550001000"}
    assert call.incoming_to == "+15550001000"
    assert call.incoming_from == "+1234567890"
    assert call.caller_id_number == "+1234567890"
    assert call.plan.transport == :web
    assert call.plan.participants["visitor"].connection.service == "primary-phone"
    assert call.plan.participants["staff"].connection.number == "+15550001001"
    assert call.plan.participants["staff"].outbound_from == "+15550001000"
    assert call.plan.call_variables.sections["caller"].value == %{"phone_number" => "+1234567890"}
    assert {:ok, ^stored} = Flows.fetch(ctx.tenant, stored.flow_id, 1, options)

    changed =
      Keyword.put(
        options,
        :telephony_service_repository,
        TestTelephonyServiceRepository.repository([%{key: ctx.tenant}])
      )

    assert {:error, :stale_bindings} = Draft.build(ctx.actor, check, changed)
  end

  test "outgoing flows and an incompatible phone variable fail before permission", ctx do
    options =
      Keyword.put(
        ctx.options,
        :telephony_service_repository,
        TestTelephonyServiceRepository.repository([%{key: ctx.tenant}])
      )

    outgoing =
      ctx.source
      |> Map.delete(:incoming_call)
      |> Map.put(:outgoing_call, %{callee: "visitor", handled_by: "agent"})
      |> put_in([:participants, "visitor", :connection], %{
        service: "primary-phone",
        mode: "dial",
        number: "+15550001111"
      })

    {:ok, out} = Flows.save(ctx.tenant, outgoing, options)

    assert {:error, :outgoing_unsupported} =
             Draft.check(ctx.actor, ctx.tenant, out.flow_id, 1, options)

    phone =
      put_in(ctx.source, [:participants, "visitor", :connection], %{
        service: "primary-phone",
        mode: "receive",
        admission: "start_call",
        number: "+15550001000"
      })

    {:ok, plain} = Flows.save(ctx.tenant, phone, options)
    assert {:ok, check} = Draft.check(ctx.actor, ctx.tenant, plain.flow_id, 1, options)

    assert {:ok, %{initial_variables: empty, caller_id_number: "+1234567890"}} =
             Draft.build(ctx.actor, check, options)

    assert empty == %{}

    invalid =
      Map.put(phone, :call_variables, %{
        sections: %{
          "caller" => %{
            schema: %{type: "object", properties: %{"phone_number" => %{type: "integer"}}}
          }
        }
      })

    {:ok, incompatible} = Flows.save(ctx.tenant, invalid, options)

    assert {:error, %{details: %{"path" => path}}} =
             Draft.check(ctx.actor, ctx.tenant, incompatible.flow_id, 1, options)

    assert List.last(path) == "phone_number"
  end

  test "draft checks do not fetch custom wait audio. Admission fetches it once", ctx do
    cache = start_supervised!({AssetCache, maximum_entries: 8, maximum_bytes: 8_388_608})
    path = Application.app_dir(:vxpipe_call_engine, "priv/audio/wait_sounds/connection-cue.wav")
    result = {:ok, %Download{body: File.read!(path), content_type: "audio/wav"}}
    fetcher = {TestOpeningAudioFetcher, [observer: self(), response: result]}
    options = Keyword.put(ctx.options, :wait_sound_settings, cache: cache, fetcher: fetcher)
    url = "https://example.invalid/flow-dialer-cold.wav"
    source = Map.put(ctx.source, :wait_sounds, %{call_setup: url})
    assert {:ok, stored} = Flows.save(ctx.tenant, source, options)
    assert {:ok, check} = Draft.check(ctx.actor, ctx.tenant, stored.flow_id, 1, options)
    refute_received {:test_opening_audio_fetch, _, _}
    assert {:ok, _} = Draft.build(ctx.actor, check, options)
    assert_received {:test_opening_audio_fetch, ^url, _}
    refute_received {:test_opening_audio_fetch, _, _}
  end

  test "web receivers are deferred without blocking unreferenced participants", ctx do
    for admission <- ["transfer", "start_call"] do
      source =
        put_in(ctx.source, [:participants, "desk"], %{
          type: "human",
          connection: %{service: "web", mode: "receive", admission: admission}
        })

      {:ok, unused} = Flows.save(ctx.tenant, source, ctx.options)
      assert {:ok, _} = Draft.check(ctx.actor, ctx.tenant, unused.flow_id, 1, ctx.options)

      source =
        if admission == "transfer",
          do: put_in(source, [:participants, "agent", :transfers], ["desk"]),
          else: put_in(source, [:incoming_call, :handled_by], "desk")

      {:ok, draft} = Flows.save(ctx.tenant, source, ctx.options)

      assert {:error, :web_staff_unsupported} =
               Draft.check(ctx.actor, ctx.tenant, draft.flow_id, 1, ctx.options)
    end
  end
end
