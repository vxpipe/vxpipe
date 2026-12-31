defmodule Vxpipe.Calls.SpeechFlowPublicationTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.ModelCatalog
  alias Vxpipe.Calls.{Administration, Flows, TestMemoryRepository}

  setup do
    repository = start_supervised!(TestMemoryRepository)

    options = [
      credential_repository: TestMemoryRepository.credential_repository(repository),
      flow_repository: TestMemoryRepository.flow_repository(repository),
      provider_credential_repository: {__MODULE__, :speech_inventory},
      registries: %{host_tools: %{}}
    ]

    assert {:ok, tenant, _} = Administration.bootstrap_tenant("Speech tests", [:admin], options)
    [tenant: tenant, options: options]
  end

  test "a caller recognizer survives becoming optional and drives the next publication", c do
    recognizer = %{
      provider: "deepgram",
      model: "flux-general-en",
      credential_name: "default",
      options: %{encoding: "linear16", sample_rate: 48_000}
    }

    path = [:defaults, :capabilities, :speech_to_text]
    required = put_in(flow_input(), path, recognizer)
    assert {:ok, first} = Flows.save(c.tenant.key, required, c.options)
    assert first.validation_errors == []
    opts = Keyword.put(c.options, :flow_id, first.flow_id)
    optional = put_in(live_three(), path, recognizer)
    assert {:ok, second} = Flows.save(c.tenant.key, optional, opts)
    assert second.validation_errors == []
    assert {:ok, saved} = Flows.fetch(c.tenant.key, first.flow_id, second.revision, c.options)
    field = ["defaults", "capabilities", "speech_to_text"]
    assert get_in(saved.source, field) == get_in(first.source, field)

    assert %{
             "provider" => "deepgram",
             "credential_name" => "default",
             "options" => %{"sample_rate" => 48_000}
           } = get_in(saved.source, field)

    assert {:ok, live} = Flows.publish(c.tenant.key, first.flow_id, 2, c.options)
    assert live.publication.transcript_sources["caller"] == "human_stt"
  end

  test "a configured sample cannot switch to a newer publication of the chosen revision", %{
    tenant: tenant,
    options: options
  } do
    {TestMemoryRepository, repo} = options[:flow_repository]
    assert {:ok, draft} = Flows.save(tenant.key, live_three(), options)

    assert {:ok, original} =
             TestMemoryRepository.publish_revision(
               repo,
               tenant.key,
               draft.flow_id,
               1,
               draft.inserted_at,
               :legacy
             )

    actor = %Vxpipe.Identity.Principal{
      user_public_id: "user",
      session_public_id: "session",
      account_kind: :member,
      grants: MapSet.new(["calls.write"]),
      assigned_tenants: %{tenant.key => :read_write},
      all_tenant_actions: MapSet.new()
    }

    config = %{flow: original.source, initial_variables: %{}, tenant_key: tenant.key}

    racing =
      Keyword.merge(options,
        flow_repository: {__MODULE__, {repo, original}},
        call_repository: TestMemoryRepository.call_repository(repo)
      )

    assert {:error, :flow_publication_changed} =
             Vxpipe.Calls.prepare_configured_sample(actor, config, racing)

    assert Agent.get(repo, &(map_size(&1.calls) == 0 and map_size(&1.tokens) == 0))
    assert {:ok, _token} = Vxpipe.Calls.prepare_configured_sample(actor, config, racing)
  end

  def find_by_original_name({_repo, original}, tenant, name) do
    assert tenant == original.tenant_key and name == original.source["name"]
    {:ok, [original.flow_id]}
  end

  def fetch_published_revision({repo, original}, tenant, id) do
    selected = TestMemoryRepository.fetch_published_revision(repo, tenant, id)

    assert {:ok, %{publication: %{version: 2}}} =
             TestMemoryRepository.publish_revision(
               repo,
               tenant,
               id,
               1,
               original.inserted_at,
               :selected
             )

    selected
  end

  test "a same-revision policy change rejects stale web reads and pins the new call without retargeting the old one",
       %{tenant: tenant, options: options} do
    alias Vxpipe.Calls.{PreparedCallFactory, Principal}
    {TestMemoryRepository, repo} = options[:flow_repository]
    opts = Keyword.put(options, :call_repository, TestMemoryRepository.call_repository(repo))

    actor = %Principal{
      tenant_key: tenant.key,
      api_key_id: "publication-reader",
      scopes: MapSet.new([:calls])
    }

    assert {:ok, draft} = Flows.save(tenant.key, live_three(), opts)

    assert {:ok, legacy} =
             TestMemoryRepository.publish_revision(
               repo,
               tenant.key,
               draft.flow_id,
               1,
               draft.inserted_at,
               :legacy
             )

    [route] = legacy.routes

    assert {:ok, first, token} =
             Vxpipe.Calls.prepare_call(
               actor,
               route.key,
               %{},
               Keyword.put(opts, :transcript_policy, :selected)
             )

    assert is_nil(first.plan.transcript_policy)
    assert first.flow_publication_version == 1
    assert route.flow_publication_version == 1
    assert legacy.publication.version == 1

    # Same Flow, saved revision, route key and timestamp. Only the version changes.
    racing =
      Keyword.put(opts, :call_id_generator, fn ->
        assert {:ok, _} =
                 TestMemoryRepository.publish_revision(
                   repo,
                   tenant.key,
                   draft.flow_id,
                   1,
                   draft.inserted_at,
                   :selected
                 )

        Vxpipe.Calls.PublicId.uuid()
      end)

    assert {:error, :flow_publication_changed} =
             Vxpipe.Calls.prepare_call(actor, route.key, %{}, racing)

    assert Agent.get(repo, &(map_size(&1.calls) == 1 and map_size(&1.tokens) == 1))

    assert {:ok, current} =
             TestMemoryRepository.fetch_published_revision(repo, tenant.key, draft.flow_id)

    assert current.publication.version == 2
    assert {:error, :flow_publication_changed} = Vxpipe.Calls.PublishedFlow.for_route(route, opts)

    assert {:ok, second, _} =
             Vxpipe.Calls.prepare_call(
               actor,
               route.key,
               %{},
               Keyword.put(opts, :transcript_policy, :legacy)
             )

    assert second.flow_publication_version == 2
    assert second.plan.transcript_policy == :selected
    assert second.plan.transcript_sources.caller == :human_stt

    assert {:ok, ^first} = Vxpipe.Calls.fetch_call(tenant.key, first.id, opts)

    assert {:ok, claim} =
             Vxpipe.Calls.claim_join_token(
               token.secret,
               %{tenant_key: tenant.key, call_id: first.id, participant_key: route.key},
               opts
             )

    assert claim.call.plan_digest == first.plan_digest
    assert is_nil(claim.call.plan.transcript_policy)

    mismatched = put_in(current.publication.transcript_sources["caller"], "sts")

    assert {:error, :invalid_publication} =
             PreparedCallFactory.build_published(mismatched, %{}, :web, opts)

    assert {:error, :invalid_publication} =
             PreparedCallFactory.build_published(%{current | publication: nil}, %{}, :web, opts)
  end

  test "a policy change republishes Live 3 once, preserving immutable source and prior routes", %{
    tenant: tenant,
    options: options
  } do
    {TestMemoryRepository, repo} = options[:flow_repository]
    input = live_three()
    assert {:ok, draft} = Flows.save(tenant.key, input, options)

    publish = fn policy ->
      TestMemoryRepository.publish_revision(
        repo,
        tenant.key,
        draft.flow_id,
        draft.revision,
        DateTime.utc_now(),
        policy
      )
    end

    assert {:ok, old} = publish.(:legacy)
    assert old.publication.version == 1
    assert old.publication.transcript_policy == nil
    assert {:ok, selected} = publish.(:selected)
    assert selected.publication.version == 2
    assert selected.publication.transcript_policy == "selected"
    assert selected.publication.transcript_sources["caller"] == "human_stt"
    assert selected.revision == old.revision
    assert selected.source_digest == old.source_digest
    assert Enum.map(selected.routes, & &1.key) == Enum.map(old.routes, & &1.key)
    assert {:ok, ^selected} = publish.(:selected)
    assert {:ok, ^selected} = publish.(:legacy)

    assert {:ok, ^selected} =
             TestMemoryRepository.fetch_published_revision(repo, tenant.key, draft.flow_id)

    assert {:ok, changed} =
             Flows.save(
               tenant.key,
               Map.put(input, :name, "Changed"),
               Keyword.put(options, :flow_id, draft.flow_id)
             )

    assert {:error, :publication_downgrade} =
             TestMemoryRepository.publish_revision(
               repo,
               tenant.key,
               changed.flow_id,
               changed.revision,
               DateTime.utc_now(),
               :legacy
             )

    assert {:ok, current} =
             TestMemoryRepository.fetch_published_revision(repo, tenant.key, draft.flow_id)

    assert current.publication.version == 2
    assert current.publication.unpublished_changes
    assert current.routes == selected.routes
  end

  for kind <- [:speech_to_text, :text_to_speech, :speech_to_speech] do
    test "publishing and reopening every installed #{kind} keeps the chosen provider, version and voice",
         %{tenant: tenant, options: options} do
      kind = unquote(kind)
      capability = Atom.to_string(kind)

      assert {:ok, providers} = ModelCatalog.providers(capability)
      assert providers != []

      for provider <- providers do
        assert {:ok, models} = ModelCatalog.models(provider.id, capability)
        assert models != []

        for model <- models do
          selection = %{
            "provider" => provider.id,
            "model" => model.id,
            "options" => voice_options(model)
          }

          source = speech_flow(kind, selection, model)
          assert {:ok, draft} = Flows.save(tenant.key, source, options)
          assert draft.validation_errors == [], inspect({selection, draft.validation_errors})

          assert {:ok, published} =
                   Flows.publish(tenant.key, draft.flow_id, draft.revision, options)

          assert {:ok, stored} = Flows.fetch(tenant.key, draft.flow_id, draft.revision, options)
          assert %DateTime{} = published.published_at
          assert stored.revision == published.revision
          assert stored.published_at == published.published_at
          actual = get_in(stored.source, ["defaults", "capabilities", capability])
          assert Map.take(actual, ~w(provider model)) == Map.take(selection, ~w(provider model))
          assert Map.get(actual, "options", %{}) == selection["options"]
        end
      end
    end
  end

  test "each public synthesis offering owns the required voice option at both Flow scopes" do
    alias Vxpipe.Calls.FlowVoiceRequirements

    assert {:ok, providers} = ModelCatalog.providers("text_to_speech")

    for provider <- providers do
      assert {:ok, models} = ModelCatalog.models(provider.id, "text_to_speech")

      for model <- models, path <- [["defaults"], ["participants", "agent"]] do
        selection = %{"provider" => provider.id, "model" => model.id}
        field = path ++ ["capabilities", "text_to_speech"]
        source = Enum.reduce(Enum.reverse(field), selection, fn key, value -> %{key => value} end)

        assert :ok =
                 FlowVoiceRequirements.validate(
                   put_in(source, field ++ ["options"], voice_options(model))
                 )

        if model.voices do
          expected = field ++ ["options", model.voices.parameter]

          assert {:error, %{code: :invalid_flow, details: %{"path" => ^expected}}} =
                   FlowVoiceRequirements.validate(source)
        else
          assert :ok = FlowVoiceRequirements.validate(source)
        end
      end
    end
  end

  defp live_three do
    input =
      speech_flow(
        :speech_to_speech,
        %{
          provider: "fish_audio",
          model: "live-3",
          options: %{voice: "1c8ce946e6c847e6a3b32a88cce2a1e4"}
        },
        %{requires_llm: true}
      )

    put_in(
      input,
      [:defaults, :capabilities, :speech_to_text],
      flow_input().defaults.capabilities.speech_to_text
    )
  end

  defp voice_options(%{voices: nil} = model), do: Map.get(model, :options, %{})

  defp voice_options(%{voices: %{parameter: key, default: id}}), do: %{key => id}

  defp voice_options(%{voices: %{parameter: key, values: voices}}),
    do: %{key => Enum.find(voices, & &1.default).id}

  defp speech_flow(:speech_to_speech, selection, model) do
    base = flow_input()
    caps = %{speech_to_speech: selection}

    caps =
      if model.requires_llm, do: Map.put(caps, :llm, base.defaults.capabilities.llm), else: caps

    %{base | defaults: %{model_type: "speech_to_speech", capabilities: caps}}
  end

  defp speech_flow(kind, selection, _model),
    do: put_in(flow_input(), [:defaults, :capabilities, kind], selection)

  def resolve(:speech_inventory, tenant_key, provider, "default") do
    payload =
      case provider do
        "soniox" -> %{"api_key" => "offline", "region" => "us"}
        "morse_code_api" -> %{"base_url" => "https://morsecode.vxpipe.com"}
        _ -> %{"api_key" => "offline"}
      end

    {:ok,
     %Vxpipe.Calls.ResolvedProviderCredential{
       credential: %Vxpipe.Calls.ProviderCredential{
         id: "speech-" <> provider,
         tenant_key: tenant_key,
         provider: provider,
         name: "default",
         auth_kind: "api_key"
       },
       payload: payload
     }}
  end

  def with_active(:speech_inventory, _tenant_key, _requirements, operation), do: operation.()

  defp flow_input do
    %{
      schema_version: "20261128.01",
      name: "Example",
      incoming_call: %{caller: "caller", handled_by: "assistant"},
      defaults: %{
        model_type: "llm",
        capabilities: %{
          speech_to_text: %{provider: "morse_code", model: "morse"},
          llm: %{provider: "fixture", model: "test"},
          text_to_speech: %{provider: "morse_code", model: "morse"}
        }
      },
      participants: %{
        "caller" => %{
          type: "human",
          connection: %{service: "web", mode: "receive", admission: "start_call"}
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
