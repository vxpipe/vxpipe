defmodule Vxpipe.Console.AdminProviderCatalogEndpointTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest

  alias Vxpipe.Console.Test.FakeUserIdentity

  @endpoint Vxpipe.Console.Endpoint
  @tenant_key "AAAAAAAAAAAAAAAA"

  setup do
    original_calls = Application.fetch_env!(:vxpipe_calls, Vxpipe.Calls)
    original_backend = Application.get_env(:vxpipe_console, :user_identity_backend)
    mount = @endpoint.config(:gateway_mount)

    Phoenix.Config.put(
      @endpoint,
      :gateway_mount,
      put_in(mount, [:endpoint, :router, :flow_authoring, :enabled], true)
    )

    on_exit(fn ->
      Phoenix.Config.put(@endpoint, :gateway_mount, mount)
      Application.put_env(:vxpipe_calls, Vxpipe.Calls, original_calls)

      if original_backend,
        do: Application.put_env(:vxpipe_console, :user_identity_backend, original_backend),
        else: Application.delete_env(:vxpipe_console, :user_identity_backend)
    end)

    Application.put_env(:vxpipe_console, :user_identity_backend, FakeUserIdentity)
    :ok
  end

  setup do
    Vxpipe.Identity.TestMorseDiagnostics.enable()
  end

  test "authorized operator and platform catalogs agree on agent transcription eligibility" do
    configure_repository({:ok, %{tenant: %{key: @tenant_key, name: "Example"}, bindings: []}})
    auth = authenticate()

    for {provider, id, eligible} <- [
          {"morse_code", "morse", true},
          {"mistral", "voxtral-mini-transcribe-realtime-3-1", true},
          {"mistral", "voxtral-mini-transcribe-realtime-3-0", true},
          {"deepgram", "flux-general-en", false}
        ] do
      path = "/api/tenants/#{@tenant_key}/providers/#{provider}/models?capability=speech_to_text"
      admin = auth |> recycle() |> https_get("/admin" <> path) |> json_response(200)
      public = auth |> recycle() |> https_get(path) |> json_response(200)

      assert admin["models"] == public["models"]

      assert %{"supports_agent_transcription" => ^eligible} =
               item =
               Enum.find(admin["models"], &(&1["id"] == id))

      assert item["supports_streaming_agent_transcription"] == true == (provider == "mistral")

      if provider == "mistral" do
        assert item["default"] == (id == "voxtral-mini-transcribe-realtime-3-1")
      end
    end
  end

  test "operator catalog routes expose installed models and safe credential availability" do
    configure_repository({:ok, %{tenant: %{key: @tenant_key, name: "Example"}, bindings: []}})
    path = "/admin/api/tenants/#{@tenant_key}/providers"
    response = authenticate() |> recycle() |> https_get(path <> "?capability=text_to_speech")
    providers = json_response(response, 200)["providers"]
    assert Enum.any?(providers, &(&1["id"] == "deepgram" and not &1["credential_available"]))
    assert Plug.Conn.get_resp_header(response, "cache-control") == ["no-store"]
    assert_received {:operator_bindings_requested, @tenant_key}

    response =
      authenticate()
      |> recycle()
      |> https_get(path <> "/deepgram/models?capability=text_to_speech")

    assert [%{"id" => "flux", "voices" => %{"default" => "hannah"}}] =
             json_response(response, 200)["models"]

    refute response.resp_body =~ "api_key"
  end

  test "speech discovery reports per-model LLM and transcript requirements without credentials" do
    configure_repository({:ok, %{tenant: %{key: @tenant_key, name: "Example"}, bindings: []}})
    path = "/admin/api/tenants/#{@tenant_key}/providers"
    auth = authenticate()
    response = auth |> recycle() |> https_get(path <> "?capability=speech_to_speech")
    providers = json_response(response, 200)["providers"]
    assert Enum.any?(providers, &(&1["id"] == "fish_audio" and not &1["credential_available"]))

    for {provider, models} <- [
          {"smallest_ai", ["hydra-v1.1"]},
          {"morse_code", ["morse"]},
          {"fish_audio", ["realtime-1-mini"]},
          {"google",
           ["gemini-4-live", "gemini-live-1", "gemini-3.8-live", "gemini-live-duplex-1"]},
          {"openai", ["gpt-live-1", "gpt-live-1.1", "gpt-live-1.2"]},
          {"elevenlabs", ["eleven_realtime_v1_mini", "eleven_realtime_v1_max"]}
        ] do
      response =
        auth |> recycle() |> https_get(path <> "/#{provider}/models?capability=speech_to_speech")

      listed = json_response(response, 200)["models"]

      public_path =
        "/api/tenants/#{@tenant_key}/providers/#{provider}/models?capability=speech_to_speech"

      public = auth |> recycle() |> https_get(public_path) |> json_response(200)
      assert public["models"] == listed

      for item <- listed do
        independent? = provider == "smallest_ai"

        assert %{"requires_input_stt" => ^independent?, "requires_output_stt" => ^independent?} =
                 item

        assert item["requires_streaming_agent_transcription"] == true == independent?
        refute item["id"] == "morse-duplex"
      end

      for id <- models,
          do: assert(Enum.any?(listed, &(&1["id"] == id and &1["requires_llm"] == false)))

      if provider == "fish_audio" do
        assert Enum.any?(listed, &(&1["id"] == "live-3" and &1["requires_llm"] == true))
      end

      refute response.resp_body =~ "api_key"
    end
  end

  test "Decisions discovery reuses authorized connections for TypeSafe, Google and OpenAI" do
    auth = authenticate()
    path = "/api/tenants/#{@tenant_key}/providers"
    tenant = %{key: @tenant_key, name: "Example"}

    for connected? <- [false, true] do
      bindings =
        if connected?,
          do:
            Enum.map(~w(google jev openai), fn provider ->
              %{
                provider: provider,
                name: provider,
                credential_id: provider <> "-id",
                source: :tenant,
                status: :connected,
                platform_available: false,
                saved_fields: ["api_key"],
                last_validated_at: nil
              }
            end),
          else: []

      configure_repository({:ok, %{tenant: tenant, bindings: bindings}})

      providers =
        auth
        |> recycle()
        |> https_get(path <> "?capability=decisions")
        |> json_response(200)
        |> Map.fetch!("providers")

      assert Enum.map(providers, & &1["id"]) == ~w(google jev openai)

      assert Enum.all?(
               providers,
               &(&1["credential_available"] == connected? and &1["credential_required"])
             )

      assert Enum.find(providers, &(&1["id"] == "jev"))["name"] == "TypeSafe"
    end
  end

  test "catalog errors distinguish invalid capability, unavailable provider and missing tenant" do
    configure_repository({:ok, %{tenant: %{key: @tenant_key, name: "Example"}, bindings: []}})
    path = "/admin/api/tenants/#{@tenant_key}/providers"

    for suffix <- ["", "?capability[]=text_to_speech", "?capability=invalid"] do
      response = authenticate() |> recycle() |> https_get(path <> suffix)
      assert json_response(response, 422) == %{"error" => %{"code" => "invalid_capability"}}
    end

    response =
      authenticate()
      |> recycle()
      |> https_get(path <> "/unknown/models?capability=text_to_speech")

    assert json_response(response, 404) == %{"error" => %{"code" => "provider_not_found"}}

    configure_repository({:error, :tenant_not_found})
    response = authenticate() |> recycle() |> https_get(path <> "?capability=text_to_speech")
    assert json_response(response, 404) == %{"error" => %{"code" => "tenant_not_found"}}

    configure_repository({:error, {:database_error, "private-sentinel"}})
    response = authenticate() |> recycle() |> https_get(path <> "?capability=text_to_speech")

    assert json_response(response, 503) == %{
             "error" => %{"code" => "provider_catalog_unavailable"}
           }
  end

  test "ElevenLabs STS catalog exposes Mini and Max with public voice metadata" do
    configure_repository({:ok, %{tenant: %{key: @tenant_key, name: "Example"}, bindings: []}})
    path = "/admin/api/tenants/#{@tenant_key}/providers"
    response = authenticate() |> recycle() |> https_get(path <> "?capability=speech_to_speech")

    assert Enum.any?(json_response(response, 200)["providers"], fn provider ->
             provider["id"] == "elevenlabs" and provider["credential_required"] and
               not provider["credential_available"]
           end)

    response =
      authenticate()
      |> recycle()
      |> https_get(path <> "/elevenlabs/models?capability=speech_to_speech")

    models = json_response(response, 200)["models"]
    assert Enum.map(models, & &1["id"]) == ["eleven_realtime_v1_mini", "eleven_realtime_v1_max"]
    assert Enum.find(models, & &1["default"])["id"] == "eleven_realtime_v1_mini"

    for model <- models do
      assert model["voices"] == %{
               "type" => "free_text",
               "default" => "brian",
               "parameter" => "voice"
             }
    end

    refute response.resp_body =~ "api_key"
  end

  test "anonymous requests cannot query a tenant catalog" do
    response = https_get("/admin/api/tenants/#{@tenant_key}/providers?capability=text_to_speech")
    assert json_response(response, 401) == %{"error" => %{"code" => "session_required"}}
    refute_received {:operator_bindings_requested, _}
  end

  test "canonical catalogs use the session with legacy model metadata and optional pagination" do
    configure_repository({:ok, %{tenant: %{key: @tenant_key, name: "Example"}, bindings: []}})
    suffix = "/tenants/#{@tenant_key}/providers/deepgram/models?capability=text_to_speech"
    auth = authenticate()
    legacy = auth |> recycle() |> https_get("/admin/api" <> suffix) |> json_response(200)
    canonical = auth |> recycle() |> https_get("/api" <> suffix) |> json_response(200)
    assert canonical == legacy

    paged =
      auth |> recycle() |> https_get("/api" <> suffix <> "&page_size=1") |> json_response(200)

    assert paged["items"] == canonical["models"]

    assert paged["pagination"] == %{
             "page" => 1,
             "page_size" => 1,
             "total" => 1,
             "total_pages" => 1
           }

    invalid =
      auth
      |> recycle()
      |> Plug.Conn.put_req_header("authorization", "Basic invalid")
      |> https_get("/api" <> suffix)

    assert json_response(invalid, 401)["error"]["code"] == "invalid_api_key"
    assert json_response(https_get("/api" <> suffix), 401)["error"]["code"] == "session_required"
  end

  test "platform onboarding receives model listings before any tenant exists" do
    configure_repository({:ok, %{tenant: nil, bindings: []}})
    response = authenticate() |> recycle() |> https_get("/admin/api/platform/services")

    assert [%{"id" => "flux", "voices" => %{"default" => "hannah"}}] =
             json_response(response, 200)["model_catalog"]["text_to_speech"]["deepgram"]
  end

  defp authenticate do
    post(build_conn(), "https://localhost/auth/api/login", %{
      "email" => FakeUserIdentity.email(),
      "password" => FakeUserIdentity.password()
    })
  end

  defp configure_repository(result) do
    settings = Application.fetch_env!(:vxpipe_calls, Vxpipe.Calls)

    Application.put_env(
      :vxpipe_calls,
      Vxpipe.Calls,
      Keyword.put(settings, :provider_credential_repository, {
        Vxpipe.Console.Test.OperatorCredentialRepository,
        {self(), result}
      })
    )
  end

  defp https_get(conn \\ build_conn(), path), do: get(conn, "https://localhost#{path}")
end
