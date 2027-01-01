defmodule Vxpipe.Console.SavedSpeechSelectionsTest do
  use Vxpipe.Console.Test.PlatformEndpointCase, async: false

  import Phoenix.ConnTest, only: [json_response: 2]

  alias Vxpipe.CallEngine.CapabilityCatalog
  alias Vxpipe.Calls
  alias Vxpipe.Console.Test.MCPOAuth
  alias Vxpipe.Persistence.{CredentialKeyring, ProviderCredentialStore, Repo}

  @preview "gemini-3.1-flash-tts-preview"
  @flash "gemini-3.8-flash-tts"

  setup %{tenant: tenant} do
    {:ok, keyring} = CredentialKeyring.new("test", %{"test" => :crypto.strong_rand_bytes(32)})
    settings = Application.fetch_env!(:vxpipe_calls, Calls)

    Application.put_env(
      :vxpipe_calls,
      Calls,
      Keyword.put(
        settings,
        :provider_credential_repository,
        {ProviderCredentialStore, [repo: Repo, keyring: keyring]}
      )
    )

    assert {:ok, _} =
             Calls.ProviderCredentials.provision(
               tenant.key,
               "google",
               "saved",
               "api_key",
               %{"api_key" => "synthetic-catalog-fixture"},
               []
             )

    {:ok, full} = Calls.issue_api_key(tenant.key, "Speech selection fixture", [:admin, :calls])
    oauth = MCPOAuth.equivalent_to_api_key(full.secret)
    %{key: full, token: oauth.access_token, session: session(oauth.access_token)}
  end

  for mode <- [:inherited, :explicit] do
    test "a name edit preserves the #{mode} preview voice through HTTP, MCP and call preparation",
         data do
      original = source(unquote(mode))
      tenant = data.tenant.key

      created =
        tool(data.token, data.session, 2, "create_flow", %{
          tenant_key: tenant,
          flow_definition: original
        })

      assert %{
               "isError" => false,
               "structuredContent" => %{"flow_id" => id, "validation_errors" => []}
             } = created

      path = "/api/tenants/#{tenant}/flows/#{id}"
      edited = Map.put(original, "name", "Renamed after the catalog update")

      saved =
        rest_write(data.key.secret, :put, path, %{flow_definition: edited}) |> json_response(201)

      assert saved["flow"]["revision"] == 2

      args = %{tenant_key: tenant, flow_id: id}
      reopened = tool(data.token, data.session, 3, "get_flow", args)
      assert reopened["structuredContent"]["flow_definition"] == edited

      assert (rest(data.key.secret, path <> "?revision=1")
              |> json_response(200))["flow"]["flow_definition"] == original

      published =
        tool(data.token, data.session, 4, "publish_flow_revision", Map.put(args, :revision, 2))

      assert published["structuredContent"]["published_revision"] == 2

      call = prepare_call(data, args, 5, 2)
      assert_voice(call.plan, "assistant", @preview, "Puck")

      %{"model" => model, "options" => %{"voice" => voice}} =
        original["defaults"]["capabilities"]["text_to_speech"]

      assert_voice(call.plan, "__entry__", model, voice)
    end
  end

  test "an incomplete override cannot silently borrow the opening voice or replace the published flow",
       data do
    tenant = data.tenant.key
    original = source(:explicit)
    {:ok, saved} = Calls.save_flow(tenant, original)
    {:ok, _} = Calls.publish_flow(tenant, saved.flow_id, 1)
    args = %{tenant_key: tenant, flow_id: saved.flow_id}
    path = "/api/tenants/#{tenant}/flows/#{saved.flow_id}"
    field = ~w(participants assistant capabilities text_to_speech options voice)
    {_, invalid} = pop_in(original, field)

    http =
      rest_write(data.key.secret, :put, path, %{flow_definition: invalid}) |> json_response(422)

    assert http["error"]["path"] == field

    mcp =
      tool(data.token, data.session, 2, "update_flow", Map.put(args, :flow_definition, invalid))

    assert mcp["isError"] == true
    assert mcp["structuredContent"]["error"]["path"] == field

    read = rest(data.key.secret, path) |> json_response(200)
    assert read["flow"]["latest_revision"] == 1
    assert read["flow"]["published_revision"] == 1
    assert read["flow"]["flow_definition"] == original
  end

  test "a draft without synthesis keeps unrelated edits but cannot displace the published voice",
       data do
    tenant = data.tenant.key
    original = source(:inherited)
    {:ok, saved} = Calls.save_flow(tenant, original)
    {:ok, _} = Calls.publish_flow(tenant, saved.flow_id, 1)
    args = %{tenant_key: tenant, flow_id: saved.flow_id}
    path = "/api/tenants/#{tenant}/flows/#{saved.flow_id}"
    {_, incomplete} = pop_in(original, ~w(defaults capabilities text_to_speech))
    draft = Map.put(incomplete, "name", "Keep my edit")

    update =
      rest_write(data.key.secret, :put, path, %{flow_definition: draft}) |> json_response(201)

    errors = update["flow"]["validation_errors"]
    assert Enum.all?(errors, &(&1["code"] == "missing_model_selection"))

    assert Enum.sort(Enum.map(errors, & &1["path"])) == [
             ~w(defaults capabilities text_to_speech),
             ~w(participants __entry__ opening)
           ]

    attempt =
      tool(data.token, data.session, 2, "publish_flow_revision", Map.put(args, :revision, 2))

    assert attempt["isError"] == true
    assert attempt["structuredContent"]["error"]["code"] == "flow_not_publishable"
    read = tool(data.token, data.session, 3, "get_flow", args)["structuredContent"]
    assert read["published_revision"] == 1
    assert read["flow_definition"] == draft

    assert (rest(data.key.secret, path <> "?revision=1")
            |> json_response(200))["flow"]["flow_definition"] == original

    active = prepare_call(data, args, 4, 1)
    assert_voice(active.plan, "assistant", @preview, "Puck")

    restored = put_in(draft, ~w(defaults capabilities text_to_speech), voice(@flash, "Kore"))

    repaired =
      tool(data.token, data.session, 5, "update_flow", Map.put(args, :flow_definition, restored))

    assert %{"revision" => 3, "validation_errors" => []} = repaired["structuredContent"]

    publication =
      tool(data.token, data.session, 6, "publish_flow_revision", Map.put(args, :revision, 3))

    assert publication["structuredContent"]["published_revision"] == 3

    assert (rest(data.key.secret, path) |> json_response(200))["flow"]["flow_definition"] ==
             restored

    repaired = prepare_call(data, args, 7, 3)
    assert_voice(repaired.plan, "assistant", @flash, "Kore")
    assert_voice(repaired.plan, "__entry__", @flash, "Kore")
  end

  defp prepare_call(data, args, request_id, revision) do
    prepared =
      tool(
        data.token,
        data.session,
        request_id,
        "create_call",
        Map.put(args, :idempotency_key, "saved-voice-#{revision}")
      )

    assert %{"isError" => false, "structuredContent" => %{"call_id" => call_id}} = prepared
    assert {:ok, call} = Calls.fetch_call(data.tenant.key, call_id)
    assert call.flow_revision == revision
    call
  end

  defp assert_voice(plan, participant, model, voice) do
    selection = Map.fetch!(plan.participants, participant).capabilities.text_to_speech
    assert selection.provider == "google"
    assert selection.model == model
    assert selection.credential_name == "saved"
    assert {:ok, options} = CapabilityCatalog.speech_options(selection)
    assert Keyword.fetch!(options, :voice) == voice
  end

  defp source(mode) do
    preview = voice(@preview, "Puck")

    {default, overrides} =
      case mode do
        :inherited -> {preview, %{}}
        :explicit -> {voice(@flash, "Kore"), %{"text_to_speech" => preview}}
      end

    %{
      "schema_version" => Vxpipe.CallEngine.Flow.schema_version(),
      "defaults" => %{
        "model_type" => "llm",
        "capabilities" => %{
          "llm" => %{"provider" => "fixture", "model" => "test"},
          "speech_to_text" => %{"provider" => "morse_code", "model" => "morse"},
          "text_to_speech" => default
        }
      },
      "incoming_call" => %{"caller" => "caller", "handled_by" => "assistant"},
      "participants" => %{
        "__entry__" => %{
          "type" => "entry",
          "opening" => %{"type" => "text", "text" => "Welcome."}
        },
        "caller" => %{
          "type" => "human",
          "connection" => %{"service" => "web", "mode" => "receive", "admission" => "start_call"}
        },
        "assistant" => %{
          "type" => "agent",
          "prompt" => "Help.",
          "capabilities" => overrides,
          "first_message" => %{"mode" => "wait_for_input"},
          "tools" => %{},
          "transfers" => []
        }
      }
    }
  end

  defp voice(model, name),
    do: %{
      "provider" => "google",
      "model" => model,
      "credential_name" => "saved",
      "options" => %{"voice" => name}
    }
end
