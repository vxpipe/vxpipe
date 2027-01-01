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

  for mode <- [:off, :inherit, :explicit],
      model <- ~w(voxtral-mini-transcribe-realtime-3-0 voxtral-mini-transcribe-realtime-3-1) do
    test "Hydra #{mode} with #{model} survives saving, validation, publication and WebRTC plan replay",
         c do
      tenant = c.tenant.key
      stt = %{provider: "mistral", model: unquote(model)}
      selection = %{provider: "smallest_ai", model: "hydra-v1.1", options: %{"voice" => "maya"}}

      input =
        speech_flow(:speech_to_speech, selection, %{requires_llm: false})
        |> put_in([:defaults, :capabilities, :speech_to_text], Map.put(stt, :vad, true))

      source =
        case unquote(mode) do
          :off ->
            input

          :inherit ->
            put_in(input, [:participants, "assistant", :inherit_speech_to_text], true)

          :explicit ->
            put_in(input, [:participants, "assistant", :capabilities], %{speech_to_text: stt})
        end

      assert {:ok, draft} = Flows.save(tenant, JSON.decode!(JSON.encode!(source)), c.options)
      assert draft.validation_errors == []
      assert {:ok, live} = Flows.publish(tenant, draft.flow_id, 1, c.options)
      {TestMemoryRepository, repo} = c.options[:flow_repository]

      plan =
        public_plan(
          tenant,
          live,
          Keyword.put(c.options, :call_repository, TestMemoryRepository.call_repository(repo))
        )

      assert plan.transcript_sources.caller == :human_stt
      assert plan.participants["caller"].capabilities.speech_to_text.vad
      assert plan.participants["caller"].capabilities.speech_to_text.model == stt.model
      agent = plan.participants["assistant"].capabilities
      assert agent.speech_to_speech.provider == "smallest_ai"

      if unquote(mode) == :off do
        assert plan.transcript_sources.outputs == %{"assistant" => :none}
        assert agent.speech_to_text == nil
      else
        assert plan.transcript_sources.outputs == %{"assistant" => :agent_stt}
        assert agent.speech_to_text.provider == "mistral"
        assert agent.speech_to_text.model == stt.model
        refute agent.speech_to_text.vad
      end
    end
  end

  test "Hydra rejects buffered-only agent models and unverified greetings even with text off",
       c do
    tenant = c.tenant.key

    input =
      speech_flow(
        :speech_to_speech,
        %{provider: "smallest_ai", model: "hydra-v1.1", options: %{"voice" => "zoe"}},
        %{requires_llm: false}
      )
      |> put_in([:defaults, :capabilities, :speech_to_text], %{
        provider: "morse_code",
        model: "morse"
      })

    for source <- [
          put_in(input, [:participants, "assistant", :first_message], %{
            mode: "agent_speaks_first"
          }),
          put_in(input, [:participants, "assistant", :inherit_speech_to_text], true)
        ] do
      assert {:ok, draft} = Flows.save(tenant, source, c.options)
      assert [%{"code" => "unsupported_call_plan"} | _] = draft.validation_errors
    end
  end

  test "the latest audio-only draft and its published WebRTC route bind both sources", c do
    alias Vxpipe.Calls.Dialer.Draft
    alias Vxpipe.Calls.FlowPublication

    actor = editor(c.tenant.key)
    {TestMemoryRepository, repo} = c.options[:flow_repository]
    opts = Keyword.put(c.options, :call_repository, TestMemoryRepository.call_repository(repo))
    stt = %{provider: "morse_code", model: "morse"}
    source = audio_source(stt)
    tenant = c.tenant.key
    assert {:ok, draft} = Flows.save(tenant, source, opts)
    assert draft.validation_errors == []
    id = draft.flow_id
    assert {:ok, check} = Draft.check(actor, tenant, id, 1, opts)
    assert {:ok, private} = Draft.build(actor, check, opts)
    assert private.plan.origin == :flow_editor_dialer

    assert %{caller: :human_stt, outputs: %{"assistant" => :agent_stt}} =
             private.plan.transcript_sources

    assert Agent.get(repo, &(map_size(&1.calls) == 0 and map_size(&1.tokens) == 0))

    assert {:ok, live} = Flows.publish(tenant, id, 1, opts)

    assert live.publication.transcript_sources ==
             FlowPublication.encode(private.plan.transcript_sources)

    assert {:ok, reopened} = Flows.fetch(tenant, id, 1, opts)
    assert reopened.source == draft.source
    assert {:ok, published} = TestMemoryRepository.fetch_published_revision(repo, tenant, id)
    assert published.publication == live.publication
    assert public_plan(tenant, live, opts).transcript_sources == private.plan.transcript_sources

    edits = Keyword.put(opts, :flow_id, id)

    cleared =
      put_in(source, [:participants, "assistant", :capabilities, :speech_to_text], %{
        provider: "soniox",
        model: "stt-rt-v6"
      })

    assert {:ok, invalid} = Flows.save(tenant, cleared, edits)

    assert [
             %{
               "details" => %{
                 "path" => ["participants", "assistant", "capabilities", "speech_to_text"]
               }
             }
           ] = invalid.validation_errors

    assert {:error, :stale_revision} = Draft.build(actor, check, opts)
    assert {:error, :invalid_draft} = Draft.check(actor, tenant, id, 2, opts)
    assert {:error, {:flow_not_publishable, issues}} = Flows.publish(tenant, id, 2, opts)
    assert issues == invalid.validation_errors
    assert {:ok, active} = TestMemoryRepository.fetch_published_revision(repo, tenant, id)
    assert active.revision == 1
    assert active.source == draft.source
    assert active.publication.version == published.publication.version
    assert active.publication.transcript_sources == published.publication.transcript_sources
    assert active.publication.unpublished_changes
    assert public_plan(tenant, live, opts).transcript_sources == private.plan.transcript_sources

    native =
      put_in(source, [:defaults, :capabilities, :speech_to_speech, :model], "gemini-live-1")

    assert {:ok, changed} = Flows.save(tenant, native, edits)
    assert changed.validation_errors == []
    assert {:ok, next} = Flows.publish(tenant, id, 3, opts)
    assert next.publication.transcript_sources["outputs"] == %{"assistant" => "sts"}
    assert public_plan(tenant, next, opts).transcript_sources.outputs == %{"assistant" => :sts}

    assert {:ok, restored} = Flows.save(tenant, source, edits)
    assert restored.validation_errors == []
    assert {:ok, active} = Flows.publish(tenant, id, 4, opts)
    assert active.publication.transcript_sources == live.publication.transcript_sources
    assert public_plan(tenant, active, opts).transcript_sources == private.plan.transcript_sources
  end

  test "an active output credential is required at check, start and publication, but dormant choices stay editable",
       c do
    alias Vxpipe.Calls.Dialer.Draft

    actor = editor(c.tenant.key)
    tenant = c.tenant.key

    stt = %{
      provider: "google",
      model: "test-buffered",
      languages: ["en"],
      credential_name: "output"
    }

    raw = audio_source(stt)
    {TestMemoryRepository, repo} = c.options[:flow_repository]
    options = Keyword.put(c.options, :call_repository, TestMemoryRepository.call_repository(repo))
    opts = inventory(options, tenant, "old-output")
    assert {:ok, saved} = Flows.save(tenant, raw, opts)
    assert saved.validation_errors == []
    id = saved.flow_id
    assert {:ok, check} = Draft.check(actor, tenant, id, 1, opts)
    assert {:ok, active} = Draft.build(actor, check, opts)
    assert %{"id" => "old-output"} = active.plan.credential_bindings[{"google", "output"}]

    replaced = inventory(options, tenant, "new-output")
    assert {:error, :stale_bindings} = Draft.build(actor, check, replaced)
    missing = inventory(options, tenant, :missing)
    field = ["participants", "assistant", "capabilities", "speech_to_text"]

    assert {:error, %{code: :provider_credential_unavailable, details: %{"path" => ^field}}} =
             Draft.check(actor, tenant, id, 1, missing)

    assert {:error, %{code: :provider_credential_unavailable}} =
             Draft.build(actor, check, missing)

    assert {:error, %{code: :provider_credential_unavailable}} =
             Flows.publish(tenant, id, 1, missing)

    native = put_in(raw, [:defaults, :capabilities, :speech_to_speech, :model], "gemini-live-1")
    assert {:ok, dormant} = Flows.save(tenant, native, Keyword.put(missing, :flow_id, id))
    assert dormant.validation_errors == []

    assert %{"credential_name" => "output", "model" => "test-buffered"} =
             get_in(saved.source, field)

    assert get_in(dormant.source, field) == get_in(saved.source, field)
    assert {:ok, check} = Draft.check(actor, tenant, id, 2, missing)
    assert {:ok, native} = Draft.build(actor, check, missing)
    refute Map.has_key?(native.plan.credential_bindings, {"google", "output"})
    assert {:ok, previous} = Flows.publish(tenant, id, 2, missing)
    assert {:ok, available} = Draft.check(actor, tenant, id, 2, replaced)
    assert {:ok, unused} = Draft.build(actor, available, replaced)
    refute Map.has_key?(unused.plan.credential_bindings, {"google", "output"})

    refute Map.has_key?(
             public_plan(tenant, previous, replaced).credential_bindings,
             {"google", "output"}
           )

    assert {:error, %{code: :provider_credential_unavailable, details: %{"path" => ^field}}} =
             Flows.save(tenant, raw, Keyword.put(missing, :flow_id, id))

    assert {:ok, _} = Draft.build(actor, check, missing)
    assert {:ok, valid} = Flows.save(tenant, raw, Keyword.put(replaced, :flow_id, id))
    assert valid.validation_errors == []
    assert {:ok, check} = Draft.check(actor, tenant, id, valid.revision, replaced)
    assert {:ok, restored} = Draft.build(actor, check, replaced)
    assert %{"id" => "new-output"} = restored.plan.credential_bindings[{"google", "output"}]
    refute inspect(restored.plan) =~ "fixture-output-value"

    # Resolution still succeeds when authorization is withdrawn at publication.
    revoked = inventory(options, tenant, :revoked)
    assert {:ok, _} = Draft.build(actor, check, revoked)

    assert {:error, %{code: :provider_credential_unavailable, details: %{"path" => ^field}}} =
             Flows.publish(tenant, id, valid.revision, revoked)

    assert {:ok, current} = TestMemoryRepository.fetch_published_revision(repo, tenant, id)
    assert current.publication.version == previous.publication.version
    assert current.revision == previous.revision

    assert {:ok, published} = Flows.publish(tenant, id, valid.revision, replaced)
    plan = public_plan(tenant, published, replaced)
    assert plan.transcript_sources == restored.plan.transcript_sources
    assert %{"id" => "new-output"} = plan.credential_bindings[{"google", "output"}]
  end

  defp public_plan(tenant, published, options) do
    api = %Vxpipe.Calls.Principal{
      tenant_key: tenant,
      api_key_id: "reader",
      scopes: MapSet.new([:calls])
    }

    [route] = published.routes
    assert {:ok, public, _token} = Vxpipe.Calls.prepare_call(api, route.key, %{}, options)
    refute public.plan.origin == :flow_editor_dialer
    public.plan
  end

  defp inventory(options, tenant, state),
    do:
      Keyword.put(
        options,
        :provider_credential_repository,
        {__MODULE__, {:output, tenant, state}}
      )

  defp editor(tenant) do
    %Vxpipe.Identity.Principal{
      user_public_id: "author",
      session_public_id: "editor",
      account_kind: :member,
      grants: MapSet.new(["flows.read", "flows.write"]),
      assigned_tenants: %{tenant => :read_write},
      all_tenant_actions: MapSet.new()
    }
  end

  defp audio_source(stt) do
    speech_flow(:speech_to_speech, %{provider: "google", model: "test-audio-only"}, %{
      requires_llm: false
    })
    |> put_in([:defaults, :capabilities, :speech_to_text], %{
      provider: "morse_code",
      model: "morse"
    })
    |> put_in([:participants, "assistant", :capabilities], %{speech_to_text: stt})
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

    caps =
      if Map.get(model, :requires_input_stt),
        do: Map.put(caps, :speech_to_text, base.defaults.capabilities.speech_to_text),
        else: caps

    %{base | defaults: %{model_type: "speech_to_speech", capabilities: caps}}
  end

  defp speech_flow(kind, selection, _model),
    do: put_in(flow_input(), [:defaults, :capabilities, kind], selection)

  def resolve({:output, tenant, _}, tenant, provider, "default"),
    do: resolve(:speech_inventory, tenant, provider, "default")

  def resolve({:output, tenant, :missing}, tenant, "google", "output"), do: {:error, :not_found}

  def resolve({:output, tenant, :revoked}, tenant, "google", "output"),
    do: resolve({:output, tenant, "new-output"}, tenant, "google", "output")

  def resolve({:output, tenant, id}, tenant, "google", "output") do
    {:ok, base} = resolve(:speech_inventory, tenant, "google", "default")
    credential = %{base.credential | id: id, name: "output"}
    {:ok, %{base | credential: credential, payload: %{"api_key" => "fixture-output-value"}}}
  end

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

  def with_active({:output, tenant, state}, tenant, requirements, operation) do
    case Enum.find(requirements, &(&1.name == "output")) do
      nil ->
        operation.()

      %{provider: "google", path: path} when state in [:missing, :revoked] ->
        {:error, {:provider_credential_unavailable, path}}

      %{provider: "google"} ->
        operation.()
    end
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
