defmodule Vxpipe.Persistence.InlineTenantVoiceTest do
  use Vxpipe.Persistence.DataCase, async: false

  import Ecto.Query

  import Vxpipe.Persistence.TestTenantVoiceFixture, only: [source: 0]

  alias Vxpipe.Calls
  alias Vxpipe.Calls.{Administration, ProviderCredentials}
  alias Vxpipe.Persistence.{ProviderCredentialStore, TestTenantVoiceFixture}
  alias Vxpipe.Persistence.Schema.{Flow, FlowRevision, ParticipantRoute}

  setup do
    TestTenantVoiceFixture.new()
  end

  for setting <- [:omitted, false, true] do
    @setting setting
    test "reopening a published Flux flow preserves the alias, language order and VAD #{@setting}",
         ctx do
      speech = %{
        provider: "deepgram",
        model: "flux",
        credential_name: "default",
        options: %{encoding: "linear16", sample_rate: 16_000}
      }

      speech = if @setting == :omitted, do: speech, else: Map.put(speech, :vad, @setting)

      input =
        source()
        |> put_in([:defaults, :capabilities, :speech_to_text], speech)
        |> Map.put(:conversation_languages, ["es", "en"])

      assert {:ok, draft} = Calls.save_flow(ctx.tenant.key, input, ctx.options)
      assert draft.validation_errors == []
      assert {:ok, published} = Calls.publish_flow(ctx.tenant.key, draft.flow_id, 1, ctx.options)
      assert {:ok, reopened} = Calls.fetch_flow(ctx.tenant.key, draft.flow_id, 1, ctx.options)
      assert reopened.source == draft.source
      assert reopened.source["conversation_languages"] == ["es", "en"]
      assert reopened.source["defaults"]["capabilities"]["speech_to_text"]["model"] == "flux"
      assert [route] = published.routes
      assert {:ok, call, _} = Calls.prepare_call(ctx.principal, route.key, %{}, ctx.options)
      selection = call.plan.participants["caller"].capabilities.speech_to_text
      assert selection.provider == "deepgram"
      assert selection.credential_name == "default"
      assert selection.model == "flux-general-multi"
      assert selection.languages == ["es", "en"]
      assert selection.vad == (@setting == true)
    end
  end

  test "provisions, saves, publishes and prepares a tenant voice plan without storing secrets",
       ctx do
    assert {:ok, draft} = Calls.save_flow(ctx.tenant.key, source(), ctx.options)
    assert draft.validation_errors == []

    assert {:ok, published} =
             Calls.publish_flow(
               ctx.tenant.key,
               draft.flow_id,
               draft.revision,
               ctx.options
             )

    assert [route] = published.routes

    assert {:ok, call, token} =
             Calls.prepare_call(ctx.principal, route.key, %{}, ctx.options)

    assert call.plan.participants["assistant"].capabilities.llm.provider == "google"
    assert call.plan.participants["caller"].capabilities.speech_to_text.provider == "deepgram"
    refute :erlang.term_to_binary(call) =~ "inline-private-marker"
    refute JSON.encode!(draft.source) =~ "inline-private-marker"

    assert {:ok, claim} =
             Calls.claim_join_token(
               token.secret,
               %{tenant_key: ctx.tenant.key, call_id: call.id, participant_key: route.key},
               ctx.options
             )

    assert claim.call.id == call.id
    assert claim.call.tenant_key == ctx.tenant.key
  end

  for version <- [:missing, :legacy] do
    test "preparing an older #{version} revision preserves its stored metadata", ctx do
      {:ok, draft} = Calls.save_flow(ctx.tenant.key, source(), ctx.options)

      {:ok, published} =
        Calls.publish_flow(ctx.tenant.key, draft.flow_id, draft.revision, ctx.options)

      [route] = published.routes
      row = Repo.one!(from(r in FlowRevision, where: r.source_digest == ^draft.source_digest))

      metadata =
        case unquote(version) do
          :missing -> Map.delete(row.compiled_metadata, "agent_protocol")
          :legacy -> put_in(row.compiled_metadata, ["agent_protocol", "version"], "legacy")
        end

      historical = Repo.update!(Ecto.Changeset.change(row, compiled_metadata: metadata))
      {:ok, call, _token} = Calls.prepare_call(ctx.principal, route.key, %{}, ctx.options)
      assert call.plan.agent_protocol == draft.compiled_metadata["agent_protocol"]
      assert Repo.get!(FlowRevision, row.id) == historical
    end
  end

  for {provider, model} <- [
        {"google", "gemini-3.5-flash-lite"},
        {"openai", "gpt-6-luna"},
        {"deepseek", "deepseek-flash"},
        {"mistral", "mistral-small-latest"},
        {"fireworks", "accounts/fireworks/models/nemotron-lightning-3p5-30b-a3b"},
        {"openrouter", "google/gemini-3.5-flash-lite"},
        {"zenmux", "openai/gpt-4o"}
      ] do
    test "modern #{provider} authoring publishes and prepares without inference", ctx do
      provider = unquote(provider)
      options = ctx.options
      observer = {__MODULE__, make_ref()}

      :ok =
        :telemetry.attach(
          observer,
          [:req_llm, :request, :start],
          fn _event, _measurements, _metadata, owner -> send(owner, :authoring_inference) end,
          self()
        )

      on_exit(fn -> :telemetry.detach(observer) end)

      assert {:ok, _credential} =
               ProviderCredentials.provision(
                 ctx.tenant.key,
                 provider,
                 "modern",
                 "api_key",
                 %{"api_key" => "synthetic-modern-private-marker"},
                 options
               )

      modern =
        source()
        |> Map.put(:name, "Modern tenant voice " <> provider)
        |> put_in([:defaults, :capabilities, :llm], %{
          provider: provider,
          model: unquote(model),
          credential_name: "modern"
        })

      assert {:ok, draft} = Calls.save_flow(ctx.tenant.key, modern, options)
      assert draft.validation_errors == []
      assert draft.compiled_metadata["agent_protocol"]["version"] == "mode_message_v1"

      assert {:ok, published} =
               Calls.publish_flow(
                 ctx.tenant.key,
                 draft.flow_id,
                 draft.revision,
                 options
               )

      [route] = published.routes
      assert {:ok, call, _token} = Calls.prepare_call(ctx.principal, route.key, %{}, options)
      assert call.plan.agent_protocol == draft.compiled_metadata["agent_protocol"]
      selection = call.plan.participants["assistant"].capabilities.llm
      assert selection.provider == provider
      assert selection.model == unquote(model)
      refute :erlang.term_to_binary(call) =~ "synthetic-modern-private-marker"

      before = row_counts()
      update_options = Keyword.put(options, :flow_id, draft.flow_id)

      for invalid <- [
            put_in(modern, [:defaults, :capabilities, :llm, :options], %{
              max_tokens: "invalid"
            }),
            put_in(
              modern,
              [:defaults, :capabilities, :llm, :credential_name],
              "missing"
            )
          ] do
        assert {:error, _error} = Calls.save_flow(ctx.tenant.key, invalid, update_options)
        assert row_counts() == before
      end

      assert {:ok, current} =
               Calls.fetch_flow(ctx.tenant.key, draft.flow_id, 1, options)

      assert current.source == draft.source
      refute_received :authoring_inference
    end
  end

  test "persists the existing Zenmux selection and resolves only its named tenant credential",
       ctx do
    selection = %{
      provider: "zenmux",
      model: "openai/gpt-5",
      credential_name: "router",
      options: %{temperature: 0.2},
      provider_options: %{
        provider: %{fallback: "anthropic", routing: %{providers: ["openai", "anthropic"]}}
      }
    }

    source = put_in(source(), [:defaults, :capabilities, :llm], selection)
    before = row_counts()

    assert {:error, %{code: :provider_credential_unavailable}} =
             Calls.save_flow(ctx.tenant.key, source, ctx.options)

    assert row_counts() == before

    for tenant <- [ctx.tenant, ctx.other] do
      assert {:ok, _credential} =
               ProviderCredentials.provision(
                 tenant.key,
                 "zenmux",
                 "router",
                 "api_key",
                 %{"api_key" => "zenmux-#{tenant.key}-private-marker"},
                 ctx.options
               )
    end

    assert {:ok, draft} =
             Calls.save_flow(
               ctx.tenant.key,
               source,
               ctx.options
             )

    assert draft.validation_errors == []

    assert {:ok, published} =
             Calls.publish_flow(ctx.tenant.key, draft.flow_id, 1, ctx.options)

    assert [route] = published.routes
    assert {:ok, prepared, token} = Calls.prepare_call(ctx.principal, route.key, %{}, ctx.options)

    assert {:ok, claim} =
             Calls.claim_join_token(
               token.secret,
               %{tenant_key: ctx.tenant.key, call_id: prepared.id, participant_key: route.key},
               ctx.options
             )

    restored = claim.call.plan.participants["assistant"].capabilities.llm
    assert restored.provider == "zenmux"
    assert restored.model == "openai/gpt-5"
    assert restored.credential_name == "router"
    assert restored.options == %{"temperature" => 0.2}
    assert restored.provider_options == JSON.decode!(JSON.encode!(selection.provider_options))
    refute :erlang.term_to_binary(claim.call) =~ "private-marker"

    runtime = [credential_source: {Vxpipe.Calls.ProviderCredentialSource, ctx.options}]

    for tenant <- [ctx.tenant, ctx.other] do
      assert {:ok, resolved} =
               Vxpipe.CallEngine.CredentialSource.resolve(tenant.key, restored, runtime)

      assert resolved.payload == %{"api_key" => "zenmux-#{tenant.key}-private-marker"}
      refute inspect(resolved) =~ "private-marker"
    end

    assert {:ok, credential} =
             ProviderCredentials.resolve(ctx.tenant.key, "zenmux", "router", ctx.options)

    assert {1, _} =
             Repo.update_all(
               from(c in Vxpipe.Persistence.Schema.ProviderCredential,
                 where: c.public_id == ^credential.credential.id
               ),
               set: [status: "revoked"]
             )

    assert {:error, :provider_credential_unavailable} =
             Vxpipe.CallEngine.CredentialSource.resolve(ctx.tenant.key, restored, runtime)

    assert {:error, %{code: :provider_credential_unavailable}} =
             Calls.prepare_call(ctx.principal, route.key, %{}, ctx.options)
  end

  test "another tenant cannot save the same provider selections or create any rows", ctx do
    before = row_counts()
    assert {:error, error} = Calls.save_flow(ctx.other.key, source(), ctx.options)
    assert error.code == :provider_credential_unavailable

    assert error.details["path"] in [
             ["defaults", "capabilities", "speech_to_text"],
             ["defaults", "capabilities", "llm"],
             ["defaults", "capabilities", "text_to_speech"]
           ]

    assert row_counts() == before
    refute inspect(error) =~ "inline-private-marker"
  end

  test "final authoring guard rejects platform ownership even if it is otherwise active", ctx do
    tenant = ctx.other

    {:ok, _} =
      ProviderCredentials.provision(
        :platform,
        "google",
        "shared-model",
        "api_key",
        %{"api_key" => "synthetic-platform"},
        ctx.options
      )

    requirements = [
      %{
        provider: "google",
        name: "shared-model",
        path: ["model"],
        allowed_owner: {:tenant, tenant.key}
      }
    ]

    {_module, context} = Keyword.fetch!(ctx.options, :provider_credential_repository)

    assert {:error, {:provider_service_forbidden, ["model"]}} =
             ProviderCredentialStore.with_active(context, tenant.key, requirements, fn ->
               flunk("unauthorized write ran")
             end)

    {:ok, _} =
      ProviderCredentials.provision(
        tenant.key,
        "google",
        "shared-model",
        "api_key",
        %{"api_key" => "synthetic-tenant"},
        ctx.options
      )

    assert {:ok, :saved} =
             ProviderCredentialStore.with_active(context, tenant.key, requirements, fn ->
               {:ok, :saved}
             end)
  end

  test "operator authors platform-backed specs but tenant authors require tenant services", ctx do
    operator = Vxpipe.Calls.InstallationOperator.authority()

    {:ok, issued} =
      Administration.issue_api_key(ctx.other.key, "author", [:admin, :calls], ctx.options)

    {:ok, author} = Administration.authenticate(ctx.other.key, issued.secret, :admin, ctx.options)

    for provider <- ["google", "deepgram"] do
      {:ok, _} =
        ProviderCredentials.provision(
          :platform,
          provider,
          "default",
          "api_key",
          %{"api_key" => "synthetic-platform"},
          ctx.options
        )
    end

    before = row_counts()

    assert {:error, %{code: :provider_service_forbidden}} =
             Calls.save_authorized_flow(author, ctx.other.key, source(), ctx.options)

    assert row_counts() == before

    assert {:ok, draft} =
             Calls.save_authorized_flow(operator, ctx.other.key, source(), ctx.options)

    update_options = Keyword.put(ctx.options, :flow_id, draft.flow_id)

    assert {:error, %{code: :provider_service_forbidden}} =
             Calls.save_authorized_flow(
               author,
               ctx.other.key,
               Map.put(source(), :name, "Edited"),
               update_options
             )

    assert {:error, %{code: :provider_service_forbidden}} =
             Calls.publish_authorized_flow(
               author,
               ctx.other.key,
               draft.flow_id,
               1,
               ctx.options
             )

    assert {:ok, published} =
             Calls.publish_authorized_flow(
               operator,
               ctx.other.key,
               draft.flow_id,
               1,
               ctx.options
             )

    assert [route] = published.routes
    assert {:ok, inherited, _} = Calls.prepare_call(author, route.key, %{}, ctx.options)
    assert inherited.plan.credential_bindings[{"google", "default"}]["scope"] == "platform"

    for provider <- ["google", "deepgram"] do
      {:ok, _} =
        ProviderCredentials.provision(
          ctx.other.key,
          provider,
          "default",
          "api_key",
          %{"api_key" => "synthetic-tenant"},
          ctx.options
        )
    end

    assert {:ok, tenant_call, _} = Calls.prepare_call(author, route.key, %{}, ctx.options)
    assert tenant_call.plan.credential_bindings[{"google", "default"}]["scope"] == "tenant"

    assert {:ok, updated} =
             Calls.save_authorized_flow(author, ctx.other.key, source(), update_options)

    assert updated.revision == 2

    assert {:error, :tenant_access_forbidden} =
             Calls.save_authorized_flow(author, ctx.tenant.key, source(), ctx.options)

    assert {:error, :insufficient_scope} =
             Calls.save_authorized_flow(ctx.principal, ctx.tenant.key, source(), ctx.options)
  end

  test "an inherited voice plan pins its credential owners and rejects later scope rebinding",
       ctx do
    for provider <- ["google", "deepgram"] do
      assert {:ok, _credential} =
               ProviderCredentials.provision(
                 :platform,
                 provider,
                 "default",
                 "api_key",
                 %{"api_key" => provider <> "-platform-private-marker"},
                 ctx.options
               )
    end

    {:ok, issued} =
      Administration.issue_api_key(ctx.other.key, "inherited-call", [:calls], ctx.options)

    {:ok, principal} =
      Administration.authenticate(ctx.other.key, issued.secret, :calls, ctx.options)

    assert {:ok, draft} = Calls.save_flow(ctx.other.key, source(), ctx.options)

    assert {:ok, published} =
             Calls.publish_flow(ctx.other.key, draft.flow_id, 1, ctx.options)

    assert [route] = published.routes
    assert {:ok, prepared, _token} = Calls.prepare_call(principal, route.key, %{}, ctx.options)
    assert prepared.plan.credential_bindings[{"google", "default"}]["scope"] == "platform"
    refute :erlang.term_to_binary(prepared) =~ "private-marker"

    selection = prepared.plan.participants["assistant"].capabilities.llm

    runtime = [
      credential_source: {Vxpipe.Calls.ProviderCredentialSource, ctx.options},
      credential_bindings: prepared.plan.credential_bindings
    ]

    assert {:ok, credential} =
             Vxpipe.CallEngine.CredentialSource.resolve(ctx.other.key, selection, runtime)

    assert credential.payload == %{"api_key" => "google-platform-private-marker"}

    assert {:ok, override} =
             ProviderCredentials.provision(
               ctx.other.key,
               "google",
               "default",
               "api_key",
               %{"api_key" => "new-override-marker"},
               ctx.options
             )

    assert {:error, :provider_credential_unavailable} =
             Vxpipe.CallEngine.CredentialSource.resolve(ctx.other.key, selection, runtime)

    assert {:error, %{code: :provider_credential_unavailable}} =
             Vxpipe.Calls.FlowCredentials.with_active(
               published,
               prepared.plan,
               ctx.options,
               fn ->
                 flunk("rebound credential passed the final write guard")
               end
             )

    assert {:ok, fresh, _token} = Calls.prepare_call(principal, route.key, %{}, ctx.options)
    assert fresh.plan.credential_bindings[{"google", "default"}]["id"] == override.id
  end

  for {kind, provider} <- [
        llm: "google",
        text_to_speech: "deepgram",
        speech_to_text: "deepgram"
      ],
      unavailable <- [:missing, :other_tenant, :inactive] do
    @destination_kind kind
    @destination_provider provider
    @unavailable unavailable

    test "rejects #{@unavailable} destination-only #{@destination_kind} binding before saving rows",
         ctx do
      if @unavailable != :missing do
        tenant = if @unavailable == :other_tenant, do: ctx.other, else: ctx.tenant

        assert {:ok, credential} =
                 ProviderCredentials.provision(
                   tenant.key,
                   @destination_provider,
                   "destination",
                   "api_key",
                   %{"api_key" => "destination-private-marker"},
                   ctx.options
                 )

        if @unavailable == :inactive do
          assert {1, _} =
                   Repo.update_all(
                     from(c in Vxpipe.Persistence.Schema.ProviderCredential,
                       where: c.public_id == ^credential.id
                     ),
                     set: [status: "revoked"]
                   )
        end
      end

      before = row_counts()

      assert {:error, error} =
               Calls.save_flow(
                 ctx.tenant.key,
                 destination_source(@destination_kind),
                 ctx.options
               )

      assert error.code == :provider_credential_unavailable

      assert error.details["path"] ==
               ["participants", "destination", "capabilities", Atom.to_string(@destination_kind)]

      assert row_counts() == before
      refute JSON.encode!(Vxpipe.CallEngine.Error.to_public(error)) =~ "private-marker"
    end
  end

  test "saves a whole-selection override without requiring the unused default binding", ctx do
    input =
      source()
      |> put_in([:defaults, :capabilities, :llm, :credential_name], "unused")
      |> put_in([:participants, "assistant", :capabilities], %{
        llm: %{provider: "fixture", model: "local"}
      })

    assert {:ok, draft} = Calls.save_flow(ctx.tenant.key, input, ctx.options)
    assert draft.validation_errors == []
    refute :erlang.term_to_binary(draft) =~ "private-marker"
  end

  test "a credential revoked after preflight cannot authorize a revision write", ctx do
    {ProviderCredentialStore, context} =
      Keyword.fetch!(ctx.options, :provider_credential_repository)

    switch = start_supervised!({Agent, fn -> true end})

    options =
      Keyword.put(
        ctx.options,
        :provider_credential_repository,
        {Vxpipe.Persistence.TestRevokingProviderCredentialRepository,
         Keyword.put(context, :revocation_switch, switch)}
      )

    before = row_counts()

    assert {:error, %{code: :provider_credential_unavailable}} =
             Calls.save_flow(ctx.tenant.key, source(), options)

    assert row_counts() == before
  end

  test "a credential revoked during preparation cannot authorize a prepared call write", ctx do
    assert {:ok, draft} = Calls.save_flow(ctx.tenant.key, source(), ctx.options)

    assert {:ok, published} =
             Calls.publish_flow(ctx.tenant.key, draft.flow_id, 1, ctx.options)

    assert [route] = published.routes

    {ProviderCredentialStore, context} =
      Keyword.fetch!(ctx.options, :provider_credential_repository)

    switch = start_supervised!({Agent, fn -> true end})

    options =
      Keyword.put(
        ctx.options,
        :provider_credential_repository,
        {Vxpipe.Persistence.TestRevokingProviderCredentialRepository,
         Keyword.put(context, :revocation_switch, switch)}
      )

    before = Repo.aggregate(Vxpipe.Persistence.Schema.Call, :count)

    assert {:error, %{code: :provider_credential_unavailable}} =
             Calls.prepare_call(ctx.principal, route.key, %{}, options)

    assert Repo.aggregate(Vxpipe.Persistence.Schema.Call, :count) == before
  end

  test "credential validation and its authorized write share a transaction", ctx do
    {ProviderCredentialStore, context} =
      Keyword.fetch!(ctx.options, :provider_credential_repository)

    requirements = [%{provider: "google", name: "default", path: ["llm"]}]
    before = Repo.aggregate(Vxpipe.Persistence.Schema.Tenant, :count)

    result =
      ProviderCredentialStore.with_active(context, ctx.tenant.key, requirements, fn ->
        assert Repo.in_transaction?()
        {:ok, _, _} = Administration.bootstrap_tenant("Rolled back tenant", [:calls], ctx.options)
        {:error, :controlled_write_failure}
      end)

    assert result == {:error, :controlled_write_failure}
    assert Repo.aggregate(Vxpipe.Persistence.Schema.Tenant, :count) == before
  end

  test "publication rechecks a credential revoked after save", ctx do
    assert {:ok, draft} = Calls.save_flow(ctx.tenant.key, source(), ctx.options)
    revoke_google(ctx)

    assert {:error, error} =
             Calls.publish_flow(
               ctx.tenant.key,
               draft.flow_id,
               draft.revision,
               ctx.options
             )

    assert error.code == :provider_credential_unavailable
    assert [route] = draft.routes

    assert {:error, :route_unavailable} =
             Calls.resolve_participant_route(ctx.tenant.key, route.key, ctx.options)
  end

  test "preparation rechecks current credentials and stores no call after revocation", ctx do
    assert {:ok, draft} = Calls.save_flow(ctx.tenant.key, source(), ctx.options)

    assert {:ok, published} =
             Calls.publish_flow(
               ctx.tenant.key,
               draft.flow_id,
               draft.revision,
               ctx.options
             )

    assert [route] = published.routes
    revoke_google(ctx)
    before = Repo.aggregate(Vxpipe.Persistence.Schema.Call, :count)

    assert {:error, error} = Calls.prepare_call(ctx.principal, route.key, %{}, ctx.options)
    assert error.code == :provider_credential_unavailable
    assert Repo.aggregate(Vxpipe.Persistence.Schema.Call, :count) == before
  end

  test "runtime source resolves exact tenant bindings and checks revocation on every activation",
       ctx do
    {:ok, flow} =
      Vxpipe.CallEngine.Flow.new(source(), resource_id: "source-test", revision: 1)

    selection = flow.default_capabilities.llm
    options = [credential_source: {Vxpipe.Calls.ProviderCredentialSource, ctx.options}]

    assert {:ok, credential} =
             Vxpipe.CallEngine.CredentialSource.resolve(ctx.tenant.key, selection, options)

    assert credential.tenant_id == ctx.tenant.key
    assert credential.provider == "google"
    assert credential.name == "default"
    assert credential.payload == %{"api_key" => "google-inline-private-marker"}
    refute inspect(credential) =~ "inline-private-marker"

    assert {:error, :provider_credential_unavailable} =
             Vxpipe.CallEngine.CredentialSource.resolve(ctx.other.key, selection, options)

    revoke_google(ctx)

    assert {:error, :provider_credential_unavailable} =
             Vxpipe.CallEngine.CredentialSource.resolve(ctx.tenant.key, selection, options)
  end

  defp revoke_google(ctx) do
    {:ok, credentials} = ProviderCredentials.list(ctx.tenant.key, ctx.options)
    credential = Enum.find(credentials, &(&1.provider == "google"))

    Repo.update_all(
      from(c in Vxpipe.Persistence.Schema.ProviderCredential,
        where: c.public_id == ^credential.id
      ),
      set: [status: "revoked"]
    )
  end

  defp row_counts do
    Enum.map([Flow, FlowRevision, ParticipantRoute], &Repo.aggregate(&1, :count))
  end

  defp destination_source(kind) do
    input = source()

    selection =
      input.defaults.capabilities |> Map.fetch!(kind) |> Map.put(:credential_name, "destination")

    destination =
      if kind == :speech_to_text do
        %{
          type: "human",
          connection: %{service: "web", mode: "receive", admission: "transfer"},
          capabilities: %{speech_to_text: selection}
        }
      else
        %{
          type: "agent",
          prompt: "Handle the destination request.",
          first_message: %{mode: "wait_for_input"},
          capabilities: %{kind => selection},
          tools: %{},
          transfers: []
        }
      end

    input
    |> put_in([:participants, "assistant", :transfers], ["destination"])
    |> put_in([:participants, "destination"], destination)
  end
end
