defmodule Vxpipe.Persistence.DemoSamplesTest do
  use Vxpipe.Persistence.DataCase, async: false

  alias Vxpipe.Calls.{DemoSamples, DemoSetup, InstallationOperator, ProviderCredentials}
  alias Vxpipe.Identity.Principal

  alias Vxpipe.Persistence.{
    Repo,
    CredentialKeyring,
    CredentialStore,
    FlowStore,
    DemoTenantStore,
    ProviderCredentialStore
  }

  setup do
    {:ok, keyring} = CredentialKeyring.new("test", %{"test" => :crypto.strong_rand_bytes(32)})

    options = [
      credential_repository: {CredentialStore, Repo},
      flow_repository: {FlowStore, Repo},
      demo_tenant_repository: {DemoTenantStore, Repo},
      provider_credential_repository: {ProviderCredentialStore, [repo: Repo, keyring: keyring]}
    ]

    {:ok, tenant} = DemoSetup.ensure_tenant(InstallationOperator.authority(), options)

    actor = %Principal{
      user_public_id: "user",
      session_public_id: "session",
      account_kind: :member,
      grants: MapSet.new(["tenants.write", "flows.write"]),
      assigned_tenants: %{tenant.key => :read_write},
      all_tenant_actions: MapSet.new()
    }

    [options: options, tenant: tenant, actor: actor]
  end

  test "uses existing demo binding and never creates a different tenant", context do
    assert {:ok, stored} = DemoTenantStore.fetch(Repo)
    assert stored.key == context.tenant.key
    other = "OTHERabcdefgh123"
    actor = %{context.actor | assigned_tenants: %{other => :read_write}}
    assert {:error, :not_found} = DemoSamples.install(actor, other, context.options)
    assert {:ok, ^stored} = DemoTenantStore.fetch(Repo)
  end

  test "first revision lookup is tenant-scoped, immutable and bounded", context do
    [entry | _] = DemoSamples.catalog("google")
    provision(context.tenant.key, ["deepgram", "google"], context.options)

    {:ok, first} =
      Vxpipe.Calls.save_authorized_flow(
        context.actor,
        context.tenant.key,
        entry.source,
        context.options
      )

    {:ok, _} =
      Vxpipe.Calls.save_authorized_flow(
        context.actor,
        context.tenant.key,
        Map.put(entry.source, :name, "Renamed"),
        Keyword.put(context.options, :flow_id, first.flow_id)
      )

    {:ok, second} =
      Vxpipe.Calls.save_authorized_flow(
        context.actor,
        context.tenant.key,
        entry.source,
        context.options
      )

    {:ok, _third} =
      Vxpipe.Calls.save_authorized_flow(
        context.actor,
        context.tenant.key,
        entry.source,
        context.options
      )

    assert {:ok, ids} = FlowStore.find_by_original_name(Repo, context.tenant.key, entry.name)
    assert ids == [first.flow_id, second.flow_id]
    assert {:ok, []} = FlowStore.find_by_original_name(Repo, "OTHERabcdefgh123", entry.name)
    assert {:ok, []} = FlowStore.find_by_original_name(Repo, context.tenant.key, "Renamed")

    assert {:ok, [conflict | _]} =
             DemoSamples.install(context.actor, context.tenant.key, context.options)

    assert conflict.status == :conflict
  end

  test "inherited platform services require authoring permission before writes", context do
    provision(:platform, ["deepgram", "google"], context.options)

    assert {:error, :forbidden} =
             DemoSamples.install(context.actor, context.tenant.key, context.options)

    assert Repo.aggregate(Vxpipe.Persistence.Schema.Flow, :count) == 0
    actor = %{context.actor | grants: MapSet.put(context.actor.grants, "platform_services.read")}
    assert {:ok, installed} = DemoSamples.install(actor, context.tenant.key, context.options)
    assert Enum.all?(installed, &(&1.status == :installed and &1.revision == 1))
  end

  for {provider, current, previous} <- [{"openai", "gpt-live-1.2", "gpt-live-1"}] do
    test "unchanged #{provider} speech demos retain their original revision on reinstall",
         context do
      provision(context.tenant.key, [unquote(provider)], context.options)

      assert {:ok, first} =
               DemoSamples.install(context.actor, context.tenant.key, context.options)

      row = Repo.one!(Vxpipe.Persistence.Schema.FlowRevision)
      path = ["defaults", "capabilities", "speech_to_speech"]
      assert get_in(row.source, path ++ ["model"]) == unquote(current)
      pinned = put_in(row.source, path ++ ["model"], unquote(previous))
      updated = replace_sample_source(row, pinned)

      assert {:ok, ^first} =
               DemoSamples.install(context.actor, context.tenant.key, context.options)

      assert Repo.one!(Vxpipe.Persistence.Schema.FlowRevision).source == pinned
      replace_sample_source(updated, put_in(pinned, path ++ ["options", "voice"], "custom"))

      assert {:ok, [%{status: :conflict}]} =
               DemoSamples.install(context.actor, context.tenant.key, context.options)
    end
  end

  test "reinstall does not publish an edited speech model even if it matches an earlier template",
       context do
    provision(context.tenant.key, ["openai"], context.options)

    assert {:ok, [%{flow_id: id}]} =
             DemoSamples.install(context.actor, context.tenant.key, context.options)

    assert {:ok, flow} = FlowStore.fetch_revision(Repo, context.tenant.key, id, 1)

    draft =
      put_in(flow.source, ["defaults", "capabilities", "speech_to_speech", "model"], "gpt-live-1")

    assert {:ok, %{revision: 2}} =
             Vxpipe.Calls.save_authorized_flow(
               context.actor,
               context.tenant.key,
               draft,
               Keyword.put(context.options, :flow_id, id)
             )

    assert {:ok, [%{status: :conflict}]} =
             DemoSamples.install(context.actor, context.tenant.key, context.options)

    assert {:ok, %{revision: 1}} =
             FlowStore.fetch_published_revision(Repo, context.tenant.key, id)
  end

  defp replace_sample_source(row, source) do
    digest = :crypto.hash(:sha256, JSON.encode!(source)) |> Base.encode16(case: :lower)
    Repo.update!(Ecto.Changeset.change(row, source: source, source_digest: digest))
  end

  test "reinstalling an unchanged saved sample reuses the publication", context do
    provision(context.tenant.key, ["deepgram", "openai"], context.options)
    assert {:ok, first} = DemoSamples.install(context.actor, context.tenant.key, context.options)
    row = Repo.one!(Vxpipe.Persistence.Schema.FlowRevision)

    source =
      update_in(row.source, ["defaults", "capabilities"], fn fields ->
        {selection, rest} = Map.pop!(fields, "llm")
        Map.put(rest, "model_inference", selection)
      end)

    digest = :crypto.hash(:sha256, JSON.encode!(source)) |> Base.encode16(case: :lower)
    Repo.update!(Ecto.Changeset.change(row, source: source, source_digest: digest))
    assert {:ok, ^first} = DemoSamples.install(context.actor, context.tenant.key, context.options)
  end

  test "installs and resumes under actual write-only actor beyond the directory page", context do
    provision(context.tenant.key, ["deepgram", "openai"], context.options)
    assert {:ok, first} = DemoSamples.install(context.actor, context.tenant.key, context.options)
    assert length(first) == 1
    assert Enum.all?(first, &(&1.status == :installed and &1.revision == 1))
    # Later unrelated specs would push the samples off the former first-100 directory.
    [entry | _] = DemoSamples.catalog("openai")

    for n <- 1..101 do
      {:ok, _} =
        Vxpipe.Calls.save_authorized_flow(
          context.actor,
          context.tenant.key,
          Map.put(entry.source, :name, "Unrelated #{n}"),
          context.options
        )
    end

    assert {:ok, ^first} = DemoSamples.install(context.actor, context.tenant.key, context.options)
    assert Repo.aggregate(Vxpipe.Persistence.Schema.Flow, :count) == 102
    [sample | _] = first

    {:ok, _} =
      Vxpipe.Calls.save_authorized_flow(
        context.actor,
        context.tenant.key,
        Map.put(entry.source, :name, "Customized"),
        Keyword.put(context.options, :flow_id, sample.flow_id)
      )

    assert {:ok, [conflict | _]} =
             DemoSamples.install(context.actor, context.tenant.key, context.options)

    assert conflict.status == :conflict

    assert {:ok, published} =
             FlowStore.fetch_published_revision(Repo, context.tenant.key, sample.flow_id)

    assert published.revision == 1
    assert published.compiled_metadata["agent_protocol"]["version"] == "mode_message_v1"
  end

  for {services, expected} <- [
        {["deepseek", "soniox", "rime"],
         %{
           "llm" => "deepseek",
           "speech_to_text" => "soniox",
           "text_to_speech" => "rime"
         }},
        {["mistral"],
         %{
           "llm" => "mistral",
           "speech_to_text" => "mistral",
           "text_to_speech" => "mistral"
         }},
        {["google"],
         %{"llm" => "google", "speech_to_text" => "google", "text_to_speech" => "google"}},
        {["openai"], %{"speech_to_speech" => "openai"}}
      ] do
    @services services
    @expected expected
    test "publishes the enabled capability combination #{inspect(services)}", context do
      provision(context.tenant.key, @services, context.options)

      assert {:ok, [%{status: :installed, flow_id: id}]} =
               DemoSamples.install(context.actor, context.tenant.key, context.options)

      assert {:ok, flow} = FlowStore.fetch_revision(Repo, context.tenant.key, id, 1)
      capabilities = flow.source["defaults"]["capabilities"]

      assert Map.new(capabilities, fn {kind, selection} -> {kind, selection["provider"]} end) ==
               @expected
    end
  end

  test "a missing demo binding is not created by installation", context do
    Repo.delete_all(Vxpipe.Persistence.Schema.InstallationSetup)

    assert {:error, :not_found} =
             DemoSamples.install(context.actor, context.tenant.key, context.options)

    assert {:error, :not_found} = DemoTenantStore.fetch(Repo)
    assert Repo.aggregate(Vxpipe.Persistence.Schema.Flow, :count) == 0
  end

  for provider <- ["zenmux", "deepseek", "openrouter", "fireworks", "mistral"] do
    @provider provider
    test "installs #{@provider} samples with tenant-owned bindings", context do
      provision(context.tenant.key, ["deepgram", @provider], context.options)

      assert {:ok, installed} =
               DemoSamples.install(context.actor, context.tenant.key, context.options)

      assert Enum.all?(installed, &(&1.status == :installed and &1.revision == 1))

      assert {:ok, source} =
               FlowStore.fetch_revision(
                 Repo,
                 context.tenant.key,
                 hd(installed).flow_id,
                 1
               )

      assert source.source["defaults"]["capabilities"]["llm"]["provider"] == @provider
    end
  end

  test "concurrent installers reuse IDs and preserve publication for an identical saved revision",
       context do
    provision(context.tenant.key, ["deepgram", "google"], context.options)

    results =
      1..2
      |> Task.async_stream(
        fn _ ->
          DemoSamples.install(context.actor, context.tenant.key, context.options)
        end,
        max_concurrency: 2,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, {:ok, result}} -> result end)

    [first, second] = results
    assert first == second
    assert Repo.aggregate(Vxpipe.Persistence.Schema.Flow, :count) == 1
    [entry | _] = DemoSamples.catalog("google")
    id = hd(first).flow_id

    assert {:ok, %{revision: 2}} =
             Vxpipe.Calls.save_authorized_flow(
               context.actor,
               context.tenant.key,
               entry.source,
               context.options
               |> Keyword.put(:flow_id, id)
             )

    assert {:ok, [resumed | _]} =
             DemoSamples.install(context.actor, context.tenant.key, context.options)

    assert resumed.flow_id == id
    assert resumed.revision == 2

    assert {:ok, %{revision: 1, publication: %{version: 1, unpublished_changes: false}}} =
             FlowStore.fetch_published_revision(Repo, context.tenant.key, id)
  end

  test "connected named bindings supply the sample credentials",
       context do
    assert {:error, :sample_prerequisites_missing} =
             DemoSamples.install(context.actor, context.tenant.key, context.options)

    for provider <- ["deepgram", "google"] do
      {:ok, _} =
        ProviderCredentials.provision(
          context.tenant.key,
          provider,
          "alternate",
          "api_key",
          %{"api_key" => "synthetic-alternate"},
          context.options
        )
    end

    assert {:ok, [%{status: :installed, flow_id: id}]} =
             DemoSamples.install(context.actor, context.tenant.key, context.options)

    {:ok, flow} = FlowStore.fetch_revision(Repo, context.tenant.key, id, 1)

    assert Enum.all?(flow.source["defaults"]["capabilities"], fn {_, config} ->
             config["credential_name"] == "alternate"
           end)
  end

  test "an unreadable shadow credential cannot satisfy prerequisites", context do
    provision(:platform, ["deepgram", "deepseek"], context.options)
    actor = %{context.actor | grants: MapSet.put(context.actor.grants, "platform_services.read")}

    {:ok, own} =
      ProviderCredentials.provision(
        context.tenant.key,
        "deepgram",
        "deepgram",
        "api_key",
        %{"api_key" => "synthetic-own"},
        context.options
      )

    stored = Repo.get_by!(Vxpipe.Persistence.Schema.ProviderCredential, public_id: own.id)

    Repo.update!(
      Ecto.Changeset.change(stored,
        encrypted_payload: :crypto.strong_rand_bytes(byte_size(stored.encrypted_payload))
      )
    )

    assert {:error, :sample_prerequisites_missing} =
             DemoSamples.install(actor, context.tenant.key, context.options)

    assert Repo.aggregate(Vxpipe.Persistence.Schema.Flow, :count) == 0
    assert :ok = ProviderCredentials.delete(context.tenant.key, own.id, context.options)
    assert {:ok, installed} = DemoSamples.install(actor, context.tenant.key, context.options)
    assert Enum.all?(installed, &(&1.status == :installed))
  end

  defp provision(scope, providers, options) do
    for provider <- providers do
      {:ok, _} =
        ProviderCredentials.provision(
          scope,
          provider,
          provider,
          "api_key",
          if(provider == "soniox",
            do: %{"api_key" => "synthetic-test-key", "region" => "eu"},
            else: %{"api_key" => "synthetic-test-key"}
          ),
          options
        )
    end
  end
end
