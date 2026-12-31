defmodule Vxpipe.Persistence.FlowStoreTest do
  use Vxpipe.Persistence.DataCase, async: false

  alias Vxpipe.Calls.{Administration, Flows}
  alias Vxpipe.Persistence.{CredentialStore, FlowStore, Repo}
  alias Vxpipe.Persistence.Schema.{FlowRevision, ParticipantRoute, TelephonyRoute}

  @tenant_key "AAAAAAAAAAAAAAAA"
  @key_id "11111111-1111-4111-8111-111111111111"

  setup do
    options = [
      credential_repository: {CredentialStore, Repo},
      flow_repository: {FlowStore, Repo},
      tenant_key_generator: fn -> @tenant_key end,
      uuid_generator:
        sequence([
          @key_id,
          "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
          "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
          "cccccccc-cccc-4ccc-8ccc-cccccccccccc"
        ]),
      api_key_generator: fn -> "vxp_test-secret-value" end,
      registries: registries()
    ]

    assert {:ok, tenant, _issued} =
             Administration.bootstrap_tenant("Example tenant", [:admin], options)

    options =
      Keyword.put(
        options,
        :telephony_service_repository,
        Vxpipe.Calls.TestTelephonyServiceRepository.repository([tenant])
      )

    [tenant: tenant, options: options]
  end

  test "publishing and later replacing an agent binding preserves the original choice", c do
    alias Vxpipe.Persistence.{CredentialKeyring, FlowPublications, ProviderCredentialStore}

    tenant = c.tenant.key
    {:ok, ring} = CredentialKeyring.new("test", %{"test" => :crypto.strong_rand_bytes(32)})

    options =
      Keyword.put(
        c.options,
        :provider_credential_repository,
        {ProviderCredentialStore, [repo: Repo, keyring: ring]}
      )

    assert {:ok, _} =
             Vxpipe.Calls.ProviderCredentials.provision(
               tenant,
               "google",
               "default",
               "api_key",
               %{"api_key" => "offline"},
               options
             )

    stt = %{provider: "morse_code", model: "morse"}

    source =
      flow_input()
      |> put_in([:defaults], %{
        model_type: "speech_to_speech",
        capabilities: %{
          speech_to_speech: %{provider: "google", model: "test-audio-only"},
          speech_to_text: stt
        }
      })
      |> put_in([:participants, "assistant", :capabilities], %{speech_to_text: stt})

    assert {:ok, first} = Flows.save(tenant, source, options)
    assert first.validation_errors == []
    id = first.flow_id
    key = String.to_integer(id)

    assert {:ok, saved} = Flows.fetch(tenant, id, first.revision, options)
    expected = %{"provider" => "morse_code", "model" => "morse"}
    assert get_in(saved.source, ["defaults", "capabilities", "speech_to_text"]) == expected

    assert get_in(saved.source, ["participants", "assistant", "capabilities", "speech_to_text"]) ==
             expected

    assert {:ok, live} = Flows.publish(tenant, id, first.revision, options)

    assert live.publication.transcript_sources == %{
             "entry_caller" => "caller",
             "caller" => "human_stt",
             "outputs" => %{"assistant" => "agent_stt"}
           }

    refute FlowPublications.read(Repo, key, :selected).unpublished_changes
    assert {:ok, same} = Flows.publish(tenant, id, first.revision, options)
    assert same.publication.version == live.publication.version

    native =
      put_in(source, [:defaults, :capabilities, :speech_to_speech, :model], "gemini-live-1")

    assert {:ok, second} = Flows.save(tenant, native, Keyword.put(options, :flow_id, id))
    assert second.validation_errors == []

    assert {:error, :publication_downgrade} =
             FlowStore.publish_revision(
               Repo,
               tenant,
               id,
               second.revision,
               DateTime.utc_now(),
               :legacy
             )

    assert {:ok, restored} = Flows.publish(tenant, id, second.revision, options)

    assert restored.publication.transcript_sources == %{
             "entry_caller" => "caller",
             "caller" => "human_stt",
             "outputs" => %{"assistant" => "sts"}
           }

    assert %{rows: [[1, true, "agent_stt"], [2, true, "sts"]]} =
             Repo.query!(
               "SELECT version, agent_transcript_writer, transcript_sources #>> '{outputs,assistant}' FROM flow_publications WHERE flow_id = $1 ORDER BY version",
               [key]
             )
  end

  test "draft checks read the newest saved revision, even if it is invalid or unpublished", c do
    tenant = c.tenant.key
    assert {:ok, first} = Flows.save(tenant, flow_input(), c.options)
    id = first.flow_id
    assert {:ok, _} = Flows.publish(tenant, id, first.revision, c.options)
    assert {:error, :not_found} = FlowStore.latest_draft(Repo, "other-tenant", id)

    incomplete = update_in(flow_input(), [:defaults, :capabilities], &Map.delete(&1, :llm))
    assert {:ok, saved} = Flows.save(tenant, incomplete, Keyword.put(c.options, :flow_id, id))
    assert saved.validation_errors != []
    assert {:ok, head} = FlowStore.latest_draft(Repo, tenant, id)

    assert head ==
             Map.take(saved, [
               :tenant_key,
               :flow_id,
               :revision,
               :source_digest,
               :tenant_timezone,
               :validation_errors
             ])

    assert :ok = FlowStore.update_validation_errors(Repo, tenant, id, 2, [])
    assert {:ok, refreshed} = FlowStore.latest_draft(Repo, tenant, id)
    assert refreshed == %{head | validation_errors: []}
  end

  test "publication preview, list and write agree for identical web and phone revisions",
       %{tenant: tenant, options: options} do
    alias Vxpipe.Persistence.{AdminStore, FlowPublications}

    for input <- [flow_input(), phone_flow_input()] do
      assert {:ok, draft} = Flows.save(tenant.key, input, options)
      id = draft.flow_id
      key = String.to_integer(id)

      # A historical source previously validated by the hosted provider.
      row = Repo.get_by!(FlowRevision, flow_id: key, revision: draft.revision)
      source = live_three_source(row.source)
      row = Repo.update!(Ecto.Changeset.change(row, source: source))
      now = DateTime.utc_now()

      publish = fn policy, second ->
        FlowStore.publish_revision(
          Repo,
          tenant.key,
          id,
          draft.revision,
          DateTime.add(now, second),
          policy
        )
      end

      assert {:ok, legacy} = publish.(:legacy, 0)
      assert legacy.publication.version == 1
      assert is_nil(legacy.publication.transcript_policy)
      assert is_nil(legacy.publication.transcript_sources)

      for {policy, expected} <- [legacy: false, selected: true] do
        assert FlowPublications.read(Repo, key, policy).unpublished_changes == expected
        assert {:ok, {_, rows, _}} = AdminStore.list_flows(Repo, tenant.key, 25, 0, policy)
        assert Enum.find(rows, &(&1.id == id)).unpublished_changes == expected
      end

      assert {:ok, pinned} = publish.(:selected, 1)
      assert pinned.publication.version == 2
      assert pinned.publication.revision == legacy.revision
      assert pinned.publication.transcript_policy == "selected"

      assert pinned.publication.transcript_sources == %{
               "entry_caller" => "caller",
               "caller" => "human_stt",
               "outputs" => %{"assistant" => "sts"}
             }

      assert Enum.map(pinned.publication.history, & &1.version) == [2, 1]
      assert pinned.source == legacy.source
      assert Repo.get!(FlowRevision, row.id) == row
      refute pinned.publication.unpublished_changes

      for policy <- [:selected, :legacy] do
        assert {:ok, ^pinned} = publish.(policy, 2)
        refute FlowPublications.read(Repo, key, policy).unpublished_changes
        assert {:ok, {_, rows, _}} = AdminStore.list_flows(Repo, tenant.key, 25, 0, policy)
        refute Enum.find(rows, &(&1.id == id)).unpublished_changes
      end

      for route <- pinned.routes ++ pinned.telephony_routes do
        assert route.published_at == DateTime.add(now, 1)
      end

      assert {:ok, next} =
               Flows.save(
                 tenant.key,
                 Map.put(input, :name, "Draft"),
                 Keyword.put(options, :flow_id, id)
               )

      assert {:error, :publication_downgrade} =
               FlowStore.publish_revision(
                 Repo,
                 tenant.key,
                 id,
                 next.revision,
                 DateTime.add(now, 3),
                 :legacy
               )

      assert {:ok, current} = FlowStore.fetch_published_revision(Repo, tenant.key, id)
      assert current.publication.version == 2
      assert current.publication.unpublished_changes
      assert current.routes == pinned.routes
      assert current.telephony_routes == pinned.telephony_routes
    end
  end

  test "a missing or mismatched current event cannot be treated as an older legacy event", %{
    tenant: tenant,
    options: options
  } do
    assert {:ok, draft} = Flows.save(tenant.key, flow_input(), options)
    id = draft.flow_id
    key = String.to_integer(id)

    assert {:ok, _} =
             FlowStore.publish_revision(Repo, tenant.key, id, 1, DateTime.utc_now(), :legacy)

    assert {:ok, _} =
             Flows.save(
               tenant.key,
               Map.put(flow_input(), :name, "Second"),
               Keyword.put(options, :flow_id, id)
             )

    assert {:ok, _} =
             FlowStore.publish_revision(Repo, tenant.key, id, 2, DateTime.utc_now(), :legacy)

    first = Repo.get_by!(FlowRevision, flow_id: key, revision: 1)

    for sql <- [
          "UPDATE flow_publications SET flow_revision_id = $2 WHERE flow_id = $1 AND version = 2",
          "DELETE FROM flow_publications WHERE flow_id = $1 AND version = 2 AND flow_revision_id = $2"
        ] do
      assert %{num_rows: 1} = Repo.query!(sql, [key, first.id])

      for writer <- [:legacy, :selected] do
        assert {:error, :invalid_publication} =
                 FlowStore.publish_revision(Repo, tenant.key, id, 2, DateTime.utc_now(), writer)
      end

      assert Vxpipe.Persistence.FlowPublications.read(Repo, key).unpublished_changes
    end
  end

  defp live_three_source(source) do
    source
    |> put_in(["defaults", "model_type"], "speech_to_speech")
    |> put_in(["defaults", "capabilities", "speech_to_speech"], %{
      "provider" => "fish_audio",
      "model" => "live-3",
      "options" => %{"voice" => "1c8ce946e6c847e6a3b32a88cce2a1e4"}
    })
  end

  test "an old incomplete live revision cannot republish or change its publication", %{
    tenant: tenant,
    options: options
  } do
    source = update_in(flow_input(), [:defaults, :capabilities], &Map.delete(&1, :speech_to_text))
    assert {:ok, draft} = Flows.save(tenant.key, source, options)
    assert [issue] = draft.validation_errors
    id = draft.flow_id
    number = draft.revision

    # Simulate the prior validator having accepted this exact draft.
    assert :ok = FlowStore.update_validation_errors(Repo, tenant.key, id, number, [])

    assert {:error, :invalid_transcript_sources} =
             FlowStore.publish_revision(Repo, tenant.key, id, number, DateTime.utc_now())

    assert {:ok, %{publication: %{version: 1}}} =
             FlowStore.publish_revision(Repo, tenant.key, id, number, DateTime.utc_now(), :legacy)

    assert {:ok, old} = FlowStore.fetch_published_revision(Repo, tenant.key, id)
    assert old.validation_errors == []

    assert {:error, {:flow_not_publishable, [^issue]}} =
             Flows.publish(tenant.key, id, number, options)

    assert {:ok, live} = FlowStore.fetch_published_revision(Repo, tenant.key, id)
    assert live.publication.version == 1
    assert live.validation_errors == [issue]
    assert live.source == old.source
    assert live.source_digest == old.source_digest
    assert live.compiled_metadata == old.compiled_metadata
    assert live.publication == old.publication
    assert live.published_at == old.published_at
    assert live.routes == old.routes
  end

  test "only the last draft or publication releasing a URL starts its grace period", %{
    tenant: tenant,
    options: options
  } do
    alias Vxpipe.Persistence.Schema.DataDestination
    alias Vxpipe.Persistence.Test.DataRequestRegistration
    ctx = Vxpipe.Persistence.TenantWebhookKeys.configured(Repo)
    pin = DataRequestRegistration.destination(ctx, tenant.key)
    other = DataRequestRegistration.tenant("Other")
    foreign = DataRequestRegistration.destination(ctx, other.key)
    marker = fn registration -> Repo.get!(DataDestination, registration.id).retired_at end
    source = webhook_flow_input(pin.url)
    opts = Keyword.put(options, :uuid_generator, &Ecto.UUID.generate/0)
    assert {:ok, first} = Flows.save(tenant.key, source, opts)
    assert {:ok, second} = Flows.save(tenant.key, source, opts)
    edit = Keyword.put(opts, :flow_id, first.flow_id)
    assert {:ok, _} = Flows.save(tenant.key, flow_input(), edit)
    assert is_nil(marker.(pin))

    assert {:ok, _} =
             FlowStore.publish_revision(Repo, tenant.key, second.flow_id, 1, DateTime.utc_now())

    assert {:ok, _} =
             Flows.save(tenant.key, flow_input(), Keyword.put(opts, :flow_id, second.flow_id))

    assert is_nil(marker.(pin))

    assert {:ok, _} =
             FlowStore.publish_revision(Repo, tenant.key, second.flow_id, 2, DateTime.utc_now())

    assert %DateTime{} = retired = marker.(pin)
    assert is_nil(marker.(foreign))
    assert {:ok, _} = Flows.save(tenant.key, flow_input(), edit)
    assert retired == marker.(pin)
    assert {:ok, _} = Flows.save(tenant.key, source, edit)
    assert is_nil(marker.(pin))
    assert :ok = Vxpipe.Persistence.DataDestinationCleanup.sweep(Repo, DateTime.add(retired, 600))
    assert is_nil(Repo.get!(DataDestination, pin.id).disabled_at)

    assert {:ok, _} = Flows.save(tenant.key, flow_input(), edit)
    assert %DateTime{} = marker.(pin)

    assert {:ok, _} =
             FlowStore.publish_revision(Repo, tenant.key, second.flow_id, 1, DateTime.utc_now())

    assert is_nil(marker.(pin))
  end

  test "local Morse reopens under its current ID without changing a published revision", data do
    assert {:ok, first} = Flows.save(data.tenant.key, flow_input(), data.options)

    assert {:ok, live} =
             Flows.publish(data.tenant.key, first.flow_id, first.revision, data.options)

    row = Repo.one!(FlowRevision)
    base = ["defaults", "capabilities"]

    stored =
      Enum.reduce(~w(speech_to_text text_to_speech), row.source, fn field, source ->
        put_in(source, base ++ [field, "provider"], "morse")
      end)

    Repo.update!(Ecto.Changeset.change(row, source: stored))

    assert {:ok, saved} =
             Flows.fetch(data.tenant.key, first.flow_id, first.revision, data.options)

    for field <- ~w(speech_to_text text_to_speech) do
      assert %{"provider" => "morse_code", "model" => "morse"} =
               get_in(saved.source, base ++ [field])
    end

    edit = Keyword.put(data.options, :flow_id, first.flow_id)
    assert {:ok, draft} = Flows.save(data.tenant.key, saved.source, edit)
    refute draft.publication.unpublished_changes

    assert {:ok, {_, [listed], _}} =
             Vxpipe.Persistence.AdminStore.list_flows(Repo, data.tenant.key, 25, 0)

    refute listed.unpublished_changes

    assert {:ok, published} =
             Flows.publish(data.tenant.key, first.flow_id, draft.revision, data.options)

    assert published.publication.version == live.publication.version
    assert Repo.get!(FlowRevision, row.id).source == stored
  end

  test "reopening the same saved model preserves the live version and routes", %{
    tenant: tenant,
    options: options
  } do
    assert {:ok, first} = Flows.save(tenant.key, flow_input(), options)
    assert {:ok, live} = Flows.publish(tenant.key, first.flow_id, first.revision, options)
    row = Repo.one!(FlowRevision)

    source =
      update_in(row.source, ["defaults", "capabilities"], fn fields ->
        {llm, fields} = Map.pop!(fields, "llm")
        Map.put(fields, "model_inference", llm)
      end)

    Repo.update!(Ecto.Changeset.change(row, source: source))
    assert {:ok, reopened} = Flows.fetch(tenant.key, first.flow_id, first.revision, options)
    assert reopened.source == first.source
    edit = Keyword.put(options, :flow_id, first.flow_id)
    assert {:ok, draft} = Flows.save(tenant.key, reopened.source, edit)
    refute draft.publication.unpublished_changes

    assert {:ok, {_, [listed], _}} =
             Vxpipe.Persistence.AdminStore.list_flows(Repo, tenant.key, 25, 0)

    refute listed.unpublished_changes
    assert {:ok, republished} = Flows.publish(tenant.key, draft.flow_id, draft.revision, options)
    assert republished.publication.version == live.publication.version
    assert republished.publication.revision == live.publication.revision
  end

  test "reopening and publishing a saved error refers to the editable LLM field", %{
    tenant: tenant,
    options: options
  } do
    input = update_in(flow_input(), [:defaults, :capabilities], &Map.delete(&1, :llm))
    assert {:ok, draft} = Flows.save(tenant.key, input, options)
    [issue] = draft.validation_errors
    saved = issue |> JSON.encode!() |> String.replace("llm", "model_inference") |> JSON.decode!()
    Repo.update!(Ecto.Changeset.change(Repo.one!(FlowRevision), validation_errors: [saved]))
    assert {:ok, reopened} = Flows.fetch(tenant.key, draft.flow_id, draft.revision, options)
    assert reopened.validation_errors == [issue]

    assert {:error, {:flow_not_publishable, [^issue]}} =
             Flows.publish(tenant.key, draft.flow_id, draft.revision, options)
  end

  test "draft saves do not advance publication versions and unchanged publication preserves live routes",
       %{tenant: tenant, options: options} do
    assert {:ok, first} = Flows.save(tenant.key, flow_input(), options)

    edit_options =
      options
      |> Keyword.put(:flow_id, first.flow_id)
      |> Keyword.put(:uuid_generator, &Ecto.UUID.generate/0)

    assert {:ok, second} =
             Flows.save(tenant.key, Map.put(flow_input(), :name, "Ready"), edit_options)

    assert {:ok, third} = Flows.save(tenant.key, second.source, edit_options)
    assert third.publication.version == nil
    assert third.publication.history == []

    assert {:ok, live} =
             Flows.publish(tenant.key, third.flow_id, third.revision, options)

    assert live.publication.version == 1
    assert live.publication.revision == third.revision
    refute live.publication.unpublished_changes
    assert [event] = live.publication.history
    assert event.version == 1

    assert {:ok, changed} =
             Flows.save(tenant.key, Map.put(third.source, "name", "Changed"), edit_options)

    assert changed.publication.version == 1
    assert changed.publication.unpublished_changes
    assert changed.publication.draft_saved_at == changed.inserted_at

    assert {:ok, {_, [listed], _}} =
             Vxpipe.Persistence.AdminStore.list_flows(Repo, tenant.key, 25, 0)

    assert listed.published_version == 1
    assert listed.unpublished_changes
    assert {:ok, reverted} = Flows.save(tenant.key, third.source, edit_options)
    refute reverted.publication.unpublished_changes

    assert {:ok, {_, [listed], _}} =
             Vxpipe.Persistence.AdminStore.list_flows(Repo, tenant.key, 25, 0)

    refute listed.unpublished_changes

    assert {:ok, no_op} =
             Flows.publish(tenant.key, reverted.flow_id, reverted.revision, options)

    assert no_op.revision == reverted.revision
    assert no_op.published_at == nil
    assert no_op.publication == reverted.publication
    assert no_op.publication.history == [event]

    assert {:ok, {:ok, nested}} =
             Repo.transaction(fn ->
               Flows.publish(tenant.key, reverted.flow_id, reverted.revision, options)
             end)

    assert nested.publication == no_op.publication

    assert {:ok, still_live} =
             FlowStore.fetch_published_revision(Repo, tenant.key, first.flow_id)

    assert still_live.revision == third.revision
    assert still_live.routes == live.routes
    assert still_live.published_at == live.published_at
  end

  test "legacy allocation history returns only safe numbered refs up to the selected revision", %{
    tenant: tenant,
    options: options
  } do
    initial =
      flow_input()
      |> Map.drop([:entry_caller, :entry_receiver])
      |> Map.merge(%{
        schema_version: "20261128.01",
        incoming_call: %{caller: "caller", handled_by: "assistant"}
      })

    source =
      initial
      |> put_in([:participants, "p7"], initial.participants["assistant"])
      |> put_in([:participants, "p9007199254740992"], initial.participants["assistant"])

    assert {:ok, first} = Flows.save(tenant.key, source, options)

    assert {:ok, second} =
             Flows.save(
               tenant.key,
               initial,
               Keyword.merge(options, flow_id: first.flow_id, base_revision: first.revision)
             )

    operator = Vxpipe.Calls.InstallationOperator.authority()

    assert {:ok, %{flow: opened, participant_key_floor: 7}} =
             Vxpipe.Calls.fetch_operator_flow(operator, tenant.key, first.flow_id, options)

    assert opened.source == second.source
    refute Map.has_key?(opened.source, "participant_key_sequence")
    assert {:ok, 7} = FlowStore.participant_key_floor(Repo, tenant.key, first.flow_id, 2)
    assert {:ok, 0} = FlowStore.participant_key_floor(Repo, tenant.key, first.flow_id, 0)
    assert {:ok, 0} = FlowStore.participant_key_floor(Repo, "other-tenant", first.flow_id, 2)
  end

  test "a name-only editor save cannot retry over a concurrent numbered allocation", %{
    tenant: tenant,
    options: options
  } do
    source =
      flow_input()
      |> Map.drop([:entry_caller, :entry_receiver])
      |> Map.merge(%{
        schema_version: "20261128.01",
        incoming_call: %{caller: "caller", handled_by: "assistant"}
      })

    assert {:ok, first} = Flows.save(tenant.key, source, options)
    update = Keyword.merge(options, flow_id: first.flow_id, base_revision: first.revision)
    parent = self()

    route_id = fn ->
      unless Process.put(:first_route_generated, true) do
        send(parent, {:building_route, self()})

        receive do
          :continue_save -> :ok
        after
          5_000 -> raise "concurrent writer did not finish"
        end
      end

      Ecto.UUID.generate()
    end

    editor =
      Task.async(fn ->
        renamed = put_in(first.source, ["participants", "assistant", "name"], "Front desk")
        Flows.save(tenant.key, renamed, Keyword.put(update, :uuid_generator, route_id))
      end)

    assert_receive {:building_route, writer}, 5_000

    added =
      first.source
      |> put_in(["participants", "p1"], first.source["participants"]["assistant"])
      |> Map.put("participant_key_sequence", 1)

    assert {:ok, winner} = Flows.save(tenant.key, added, update)
    send(writer, :continue_save)
    assert Task.await(editor) == {:error, :revision_conflict}
    assert winner.source == added
    assert {:error, :not_found} = Flows.fetch(tenant.key, first.flow_id, 3, options)
  end

  test "publication history is bounded and republishing an older source is a new publication", %{
    tenant: tenant,
    options: options
  } do
    assert {:ok, first} = Flows.save(tenant.key, flow_input(), options)

    assert {:ok, initial} =
             Flows.publish(tenant.key, first.flow_id, first.revision, options)

    edit_options =
      options
      |> Keyword.put(:flow_id, first.flow_id)
      |> Keyword.put(:uuid_generator, &Ecto.UUID.generate/0)

    for number <- 2..4 do
      assert {:ok, draft} =
               Flows.save(
                 tenant.key,
                 Map.put(first.source, "name", "Version #{number}"),
                 edit_options
               )

      assert {:ok, live} =
               Flows.publish(tenant.key, draft.flow_id, draft.revision, options)

      assert live.publication.version == number
    end

    assert {:ok, restored} =
             Flows.publish(tenant.key, first.flow_id, first.revision, options)

    assert restored.publication.version == 5
    assert restored.publication.revision == first.revision
    assert restored.publication.unpublished_changes
    assert Enum.map(restored.publication.history, & &1.version) == [5, 4, 3]
    assert restored.source == initial.source

    assert {:error, :not_found} =
             Flows.fetch("another-tenant", first.flow_id, first.revision, options)
  end

  test "a preserved legacy version continues from its existing number", %{
    tenant: tenant,
    options: options
  } do
    assert {:ok, draft} = Flows.save(tenant.key, flow_input(), options)
    assert {:ok, _} = Flows.publish(tenant.key, draft.flow_id, draft.revision, options)
    id = String.to_integer(draft.flow_id)
    Repo.query!("UPDATE flows SET published_version = 6 WHERE id = $1", [id])
    Repo.query!("UPDATE flow_publications SET version = 6 WHERE flow_id = $1", [id])

    assert {:ok, changed} =
             Flows.save(
               tenant.key,
               Map.put(draft.source, "name", "Next"),
               Keyword.put(options, :flow_id, draft.flow_id)
             )

    assert changed.publication.version == 6

    assert {:ok, published} =
             Flows.publish(tenant.key, draft.flow_id, changed.revision, options)

    assert published.publication.version == 7
    assert Enum.map(published.publication.history, & &1.version) == [7, 6]
  end

  test "flow references are the database primary key", %{tenant: tenant, options: options} do
    assert {:ok, draft} = Flows.save(tenant.key, flow_input(), options)
    assert {id, ""} = Integer.parse(draft.flow_id)
    stored = Repo.get!(Vxpipe.Persistence.Schema.Flow, id)
    assert stored.tenant_id == Repo.get_by!(Vxpipe.Persistence.Schema.Tenant, key: tenant.key).id
    refute :public_id in Vxpipe.Persistence.Schema.Flow.__schema__(:fields)
    assert {:ok, fetched} = Flows.fetch(tenant.key, Integer.to_string(id), 1, options)
    assert fetched.flow_id == draft.flow_id

    for invalid <- ["not-an-id", "0", "-1", "1.5", "9223372036854775808"] do
      assert {:error, :not_found} = Flows.fetch(tenant.key, invalid, 1, options)
      assert {:error, :not_found} = Flows.publish(tenant.key, invalid, 1, options)
    end

    assert {:ok, other, _key} =
             Administration.bootstrap_tenant(
               "Other tenant",
               [:admin],
               Keyword.put(options, :tenant_key_generator, fn -> "BBBBBBBBBBBBBBBB" end)
             )

    assert {:error, :not_found} = Flows.fetch(other.key, draft.flow_id, 1, options)
    assert {:error, :not_found} = Flows.publish(other.key, draft.flow_id, 1, options)

    assert {:error, :not_found} =
             Flows.save(
               other.key,
               flow_input(),
               Keyword.put(options, :flow_id, draft.flow_id)
             )

    assert Repo.aggregate(Vxpipe.Persistence.Schema.Flow, :count) == 1
  end

  test "persists immutable revisions and only resolves the published route", %{
    tenant: tenant,
    options: options
  } do
    assert {:ok, first} = Flows.save(tenant.key, flow_input(), options)
    assert [first_route] = first.routes

    assert {:error, :route_unavailable} =
             Flows.resolve_route(tenant.key, first_route.key, options)

    assert {:ok, published} = Flows.publish(tenant.key, first.flow_id, 1, options)
    assert [published_route] = published.routes
    assert published_route.key == first_route.key
    assert %DateTime{} = published_route.published_at

    changed = Map.put(flow_input(), :name, "Second")

    assert {:ok, second} =
             Flows.save(
               tenant.key,
               changed,
               Keyword.put(options, :flow_id, first.flow_id)
             )

    assert second.revision == 2
    assert {:ok, stored_first} = Flows.fetch(tenant.key, first.flow_id, 1, options)
    assert stored_first.source["name"] == "First"
    assert second.source["name"] == "Second"

    assert {:ok, published_second} =
             Flows.publish(tenant.key, second.flow_id, 2, options)

    assert [second_route] = published_second.routes

    assert {:error, :route_unavailable} =
             Flows.resolve_route(tenant.key, first_route.key, options)

    assert {:ok, resolved_second} =
             Flows.resolve_route(tenant.key, second_route.key, options)

    assert resolved_second.flow_revision == 2
    assert Repo.aggregate(FlowRevision, :count) == 2
    assert Repo.aggregate(ParticipantRoute, :count) == 2
  end

  test "save and publish retain API-authored onset choices and reject invalid field values", %{
    tenant: tenant,
    options: options
  } do
    flow_id =
      Enum.reduce([false, true], nil, fn vad, previous_id ->
        save_options =
          if previous_id, do: Keyword.put(options, :flow_id, previous_id), else: options

        input =
          put_in(flow_input(), [:defaults, :capabilities, :speech_to_text], %{
            provider: "morse_code",
            model: "morse",
            vad: vad
          })

        assert {:ok, saved} = Flows.save(tenant.key, input, save_options)
        assert saved.source["defaults"]["capabilities"]["speech_to_text"]["vad"] == vad

        assert {:ok, published} =
                 Flows.publish(tenant.key, saved.flow_id, saved.revision, options)

        assert published.source == saved.source

        assert {:ok, fetched} =
                 Flows.fetch(tenant.key, saved.flow_id, saved.revision, options)

        assert fetched.source == saved.source
        saved.flow_id
      end)

    for invalid <- [nil, "false", 0] do
      input =
        put_in(flow_input(), [:defaults, :capabilities, :speech_to_text], %{
          provider: "morse_code",
          model: "morse",
          vad: invalid
        })

      assert {:error, error} =
               Flows.save(tenant.key, input, Keyword.put(options, :flow_id, flow_id))

      assert error.details["path"] == ["defaults", "capabilities", "speech_to_text", "vad"]
    end
  end

  test "tenant and route unique constraints reject cross-scope disclosure and duplicates", %{
    tenant: tenant,
    options: options
  } do
    assert {:ok, draft} = Flows.save(tenant.key, flow_input(), options)
    assert [route] = draft.routes
    assert {:ok, _published} = Flows.publish(tenant.key, draft.flow_id, 1, options)

    assert {:error, :route_unavailable} =
             Flows.resolve_route("BBBBBBBBBBBBBBBB", route.key, options)

    duplicate = %{route | flow_revision: 2}

    assert {:error, :participant_route_key_conflict} =
             FlowStore.insert_revision(
               Repo,
               tenant.key,
               %{draft | revision: 2, routes: [duplicate]},
               [duplicate]
             )
  end

  test "rejected publication persists the refreshed caller-ID issues on the same row", c do
    input =
      phone_flow_input()
      |> put_in([:participants, "staff"], %{
        type: "human",
        connection: %{
          service: "primary-phone",
          mode: "dial",
          number: "+15550001201",
          caller_id: %{type: "incoming_number"}
        }
      })
      |> update_in([:defaults, :capabilities], &Map.delete(&1, :llm))

    absent =
      Keyword.put(c.options, :number_reader, fn _, _ -> {:ok, %{numbers: [], next_page: nil}} end)

    present =
      Keyword.put(c.options, :number_reader, fn _, %{search: n} ->
        {:ok, %{numbers: [%{number: n}], next_page: nil}}
      end)

    assert {:ok, draft} = Flows.save(c.tenant.key, input, absent)
    assert length(draft.validation_errors) == 2

    assert {:error, {:flow_not_publishable, [%{"code" => "missing_model_selection"}] = issues}} =
             Flows.publish(c.tenant.key, draft.flow_id, draft.revision, present)

    assert {:ok, stored} = Flows.fetch(c.tenant.key, draft.flow_id, draft.revision, present)
    assert stored.validation_errors == issues
    assert is_nil(stored.published_at)
  end

  test "persists and resolves only published inbound telephony routes", %{
    tenant: tenant,
    options: options
  } do
    assert {:ok, draft} = Flows.save(tenant.key, phone_flow_input(), options)
    assert draft.routes == []
    assert [route] = draft.telephony_routes
    assert Repo.aggregate(TelephonyRoute, :count) == 1

    assert {:error, :route_unavailable} =
             Flows.resolve_telephony_route(
               {:tenant, tenant.key},
               route.service,
               route.number,
               options
             )

    assert {:ok, _published} =
             Flows.publish(tenant.key, draft.flow_id, draft.revision, options)

    assert {:ok, resolved} =
             Flows.resolve_telephony_route(
               {:tenant, tenant.key},
               route.service,
               route.number,
               options
             )

    assert resolved.participant_ref == "caller"
    assert resolved.flow_revision == draft.revision

    assert {:error, :invalid_telephony_route} =
             Flows.resolve_telephony_route(
               :application,
               route.service,
               route.number,
               options
             )
  end

  test "drafts may share a number but publishing rejects another spec's active assignment", %{
    tenant: tenant,
    options: options
  } do
    assert {:ok, first} = Flows.save(tenant.key, phone_flow_input(), options)
    assert {:ok, second} = Flows.save(tenant.key, phone_flow_input(), options)
    assert {:ok, _} = Flows.publish(tenant.key, first.flow_id, first.revision, options)

    assert {:error, :phone_number_in_use} =
             Flows.publish(tenant.key, second.flow_id, second.revision, options)

    assert {:ok, failed} =
             Flows.fetch(tenant.key, second.flow_id, second.revision, options)

    assert failed.publication.version == nil
    assert failed.publication.history == []
    assert Repo.aggregate(Vxpipe.Persistence.Schema.FlowPublication, :count) == 1

    assert {:ok, replacement} =
             Flows.save(
               tenant.key,
               phone_flow_input(),
               Keyword.put(options, :flow_id, first.flow_id)
             )

    assert {:ok, _} =
             Flows.publish(tenant.key, first.flow_id, replacement.revision, options)

    assert {:ok, current} =
             Flows.fetch(tenant.key, second.flow_id, second.revision, options)

    assert is_nil(current.published_at)
  end

  defp sequence(values) do
    key = {__MODULE__, make_ref()}
    Process.put(key, values)

    fn ->
      [value | rest] = Process.get(key)
      Process.put(key, rest)
      value
    end
  end

  test "recording warnings persist with the revision and never block publish", %{
    tenant: tenant,
    options: options
  } do
    source = Map.put(flow_input(), :media_policy, %{record_audio: true})
    unavailable = Keyword.put(options, :recording_available, false)

    assert {:ok, draft} = Flows.save(tenant.key, source, unavailable)
    assert draft.validation_errors == []

    assert [
             %{
               "code" => "recording_unavailable",
               "path" => ["media_policy", "record_audio"]
             } = warning
           ] = draft.validation_warnings

    assert is_binary(warning["reason"])

    assert {:ok, published} =
             Flows.publish(tenant.key, draft.flow_id, draft.revision, unavailable)

    assert published.validation_warnings == draft.validation_warnings

    assert {:ok, stored} =
             Flows.fetch(tenant.key, draft.flow_id, draft.revision, unavailable)

    assert stored.validation_warnings == draft.validation_warnings
  end

  defp registries do
    %{
      host_tools: %{}
    }
  end

  defp flow_input do
    %{
      schema_version: "20261128.01",
      name: "First",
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
          tools: %{},
          transfers: []
        }
      }
    }
  end

  defp webhook_flow_input(url) do
    binding = %{
      type: "platform",
      tool: "data_request",
      settings: %{
        url: url,
        export_approved: true,
        success_field: %{section: "crm", variable: "found"}
      }
    }

    flow_input()
    |> Map.put(:call_variables, %{
      sections: %{
        "crm" => %{
          schema: %{"type" => "object", "properties" => %{"found" => %{"type" => "boolean"}}}
        }
      }
    })
    |> put_in([:participants, "assistant", :variable_permissions], %{"crm" => ["read"]})
    |> put_in([:participants, "assistant", :tools], %{"data_request" => binding})
  end

  defp phone_flow_input do
    put_in(flow_input(), [:participants, "caller", :connection], %{
      service: "primary-phone",
      mode: "receive",
      admission: "start_call",
      number: "+15550001000"
    })
  end
end
