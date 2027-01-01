defmodule Vxpipe.Gateway.MCP.FlowToolsSequenceTest do
  use ExUnit.Case, async: false

  alias Vxpipe.Calls.{Administration, TestMemoryRepository}
  alias Vxpipe.Gateway.MCP.{Admission, Endpoint}
  alias Vxpipe.Gateway.Test.MCPOAuth
  import Plug.Conn
  import Plug.Test

  @version "2025-11-25"

  setup do
    repository = start_supervised!(TestMemoryRepository)

    calls_options = [
      credential_repository: {TestMemoryRepository, repository},
      flow_repository: {TestMemoryRepository, repository},
      admin_repository: {__MODULE__, self()},
      provider_credential_repository: {__MODULE__, self()},
      mcp_connection_repository: {__MODULE__, self()},
      registries: %{host_tools: %{}}
    ]

    {:ok, tenant, _} = Administration.bootstrap_tenant("MCP sequence", [:admin], calls_options)
    actor = MCPOAuth.actor(tenant.key, :flows)
    admission = start_supervised!({Admission, name: nil})

    endpoint = [
      enabled: true,
      issuer: "https://localhost",
      resource: "https://localhost/mcp",
      allowed_hosts: ["localhost"],
      admission: admission,
      authentication: {__MODULE__, actor},
      call_options: calls_options
    ]

    %{endpoint: endpoint, tenant: tenant, calls_options: calls_options}
  end

  setup do
    Vxpipe.Identity.TestMorseDiagnostics.enable()
  end

  test "model discovery distinguishes agent transcription from human-only recognition", ctx do
    call = tools(ctx)

    for {provider, id, eligible} <- [
          {"morse_code", "morse", true},
          {"mistral", "voxtral-mini-transcribe-realtime-3-1", true},
          {"mistral", "voxtral-mini-transcribe-realtime-3-0", true},
          {"deepgram", "flux-general-en", false}
        ] do
      result = call.("list_provider_models", %{provider: provider, capability: "speech_to_text"})

      assert %{"supports_agent_transcription" => ^eligible} =
               item =
               Enum.find(result["items"], &(&1["id"] == id))

      assert item["supports_streaming_agent_transcription"] == true == (provider == "mistral")

      if provider == "mistral" do
        assert item["default"] == (id == "voxtral-mini-transcribe-realtime-3-1")
      end
    end
  end

  test "update with a fresh base appends, stale base conflicts without silent retry", ctx do
    session = initialize(ctx.endpoint)

    created =
      invoke(ctx.endpoint, session, 2, "create_flow", %{
        tenant_key: ctx.tenant.key,
        flow_definition: source()
      })
      |> result()

    assert created["isError"] == false
    id = created["structuredContent"]["flow_id"]

    numbered =
      source()
      |> Map.put("participant_key_sequence", 1)
      |> put_in(["participants", "p1"], %{
        "type" => "agent",
        "prompt" => String.duplicate("Help. ", 20)
      })

    updated =
      invoke(ctx.endpoint, session, 3, "update_flow", %{
        tenant_key: ctx.tenant.key,
        flow_id: id,
        flow_definition: numbered,
        base_revision: 1
      })
      |> result()

    assert updated["isError"] == false
    assert updated["structuredContent"]["revision"] == 2

    stale =
      invoke(ctx.endpoint, session, 4, "update_flow", %{
        tenant_key: ctx.tenant.key,
        flow_id: id,
        flow_definition:
          Map.put(numbered, "participant_key_sequence", 2)
          |> put_in(["participants", "p2"], %{
            "type" => "agent",
            "prompt" => String.duplicate("Help. ", 20)
          }),
        base_revision: 1
      })
      |> result()

    assert stale["isError"] == true

    assert stale["structuredContent"]["error"]["code"] == "revision_conflict"

    # No silent retry: latest is still revision 2.
    assert {:ok, %{latest_revision: 2}} =
             Vxpipe.Calls.fetch_operator_flow(
               MCPOAuth.actor(ctx.tenant.key, :flows),
               ctx.tenant.key,
               id,
               ctx.calls_options
             )
  end

  test "model discovery includes the transcript requirements of every public speech agent", ctx do
    call = tools(ctx)

    for {provider, ids} <- [
          {"smallest_ai", ["hydra-v1.1"]},
          {"morse_code", ["morse"]},
          {"elevenlabs", ~w(eleven_realtime_v1_mini eleven_realtime_v1_max)},
          {"fish_audio", ~w(live-3 realtime-1-mini)},
          {"google", ~w(gemini-3.8-live gemini-4-live gemini-live-1 gemini-live-duplex-1)},
          {"openai", ~w(gpt-live-1 gpt-live-1.1 gpt-live-1.2)}
        ] do
      catalog =
        call.("list_provider_models", %{provider: provider, capability: "speech_to_speech"})

      assert Enum.sort(Enum.map(catalog["items"], & &1["id"])) == Enum.sort(ids)

      for item <- catalog["items"] do
        independent? = provider == "smallest_ai"

        assert %{"requires_input_stt" => ^independent?, "requires_output_stt" => ^independent?} =
                 item

        assert item["requires_streaming_agent_transcription"] == true == independent?
        assert item["requires_llm"] == (item["id"] == "live-3")
      end
    end
  end

  test "each new Google and OpenAI speech model is discoverable and publishes without an LLM",
       ctx do
    call = tools(ctx)

    for {provider, model, _} <- Vxpipe.Providers.LiveModels.conversational_speech(),
        provider != "fish_audio" do
      catalog =
        call.("list_provider_models", %{provider: provider, capability: "speech_to_speech"})

      assert Enum.any?(catalog["items"], &(&1["id"] == model and &1["requires_llm"] == false))

      definition = speech_flow(provider, model)

      assert %{"flow_id" => id, "revision" => 1, "validation_errors" => []} =
               call.("create_flow", %{flow_definition: definition})

      assert %{"published_revision" => 1} =
               call.("publish_flow_revision", %{flow_id: id, revision: 1})

      assert %{"flow_definition" => ^definition} = call.("get_flow", %{flow_id: id, revision: 1})
    end
  end

  test "speech discovery and publication keep the language model separate from Fish options",
       ctx do
    call = tools(ctx)

    catalog =
      call.("list_provider_models", %{provider: "fish_audio", capability: "speech_to_speech"})

    assert Map.new(catalog["items"], &{&1["id"], &1["requires_llm"]}) ==
             %{"live-3" => true, "realtime-1-mini" => false}

    mini = speech_flow("fish_audio", "realtime-1-mini")

    assert %{"flow_id" => id, "revision" => 1} = call.("create_flow", %{flow_definition: mini})

    assert %{"published_revision" => 1} =
             call.("publish_flow_revision", %{flow_id: id, revision: 1})

    live =
      mini
      |> put_in(["defaults", "capabilities", "speech_to_speech", "model"], "live-3")
      |> put_in(["defaults", "capabilities", "llm"], %{
        "provider" => "openai",
        "model" => "gpt-6-luna"
      })

    assert %{"validation_errors" => []} = call.("validate_flow", %{flow_definition: live})

    assert %{"revision" => 2} =
             call.("update_flow", %{flow_id: id, base_revision: 1, flow_definition: live})

    assert %{"published_revision" => 2} =
             call.("publish_flow_revision", %{flow_id: id, revision: 2})

    assert %{"flow_definition" => ^mini} = call.("get_flow", %{flow_id: id, revision: 1})
    assert %{"flow_definition" => ^live} = call.("get_flow", %{flow_id: id, revision: 2})
  end

  def resolve(_owner, tenant, provider, "default")
      when provider in ["openai", "google", "fish_audio"] do
    {:ok,
     %Vxpipe.Calls.ResolvedProviderCredential{
       credential: %Vxpipe.Calls.ProviderCredential{
         id: "fixture-#{provider}",
         tenant_key: tenant,
         owner: {:tenant, tenant},
         provider: provider,
         name: "default",
         auth_kind: "api_key"
       },
       payload: %{"api_key" => "synthetic"}
     }}
  end

  def with_active(_owner, _tenant, _requirements, operation), do: operation.()

  def list_bindings(_owner, tenant) do
    bindings =
      for provider <- ["openai", "google", "fish_audio"] do
        %{
          provider: provider,
          name: "default",
          source: :tenant,
          status: :connected,
          credential_id: "fixture-#{provider}",
          platform_available: false,
          saved_fields: ["api_key"],
          last_validated_at: nil
        }
      end

    {:ok, %{tenant: %{key: tenant, name: "Fixture"}, bindings: bindings}}
  end

  def authenticate(actor, _secret), do: {:ok, actor}
  def list(_owner, _tenant), do: {:ok, []}

  defp tools(ctx) do
    session = initialize(ctx.endpoint)

    fn name, args ->
      request = Map.put(args, :tenant_key, ctx.tenant.key)
      response = invoke(ctx.endpoint, session, System.unique_integer([:positive]), name, request)

      assert %{"result" => %{"isError" => false, "structuredContent" => content}} =
               JSON.decode!(response.resp_body)

      content
    end
  end

  defp speech_flow(provider, model) do
    Map.put(source(), "defaults", %{
      "model_type" => "speech_to_speech",
      "capabilities" => %{"speech_to_speech" => %{"provider" => provider, "model" => model}}
    })
  end

  defp source do
    %{
      "schema_version" => "20261128.01",
      "defaults" => %{
        "model_type" => "llm",
        "capabilities" => %{
          "speech_to_text" => %{"provider" => "morse_code", "model" => "morse"},
          "llm" => %{"provider" => "fixture", "model" => "test"},
          "text_to_speech" => %{"provider" => "morse_code", "model" => "morse"}
        }
      },
      "incoming_call" => %{"caller" => "caller", "handled_by" => "assistant"},
      "participants" => %{
        "caller" => %{
          "type" => "human",
          "connection" => %{"service" => "web", "mode" => "receive", "admission" => "start_call"}
        },
        "assistant" => %{"type" => "agent", "prompt" => String.duplicate("Help. ", 20)}
      }
    }
  end

  defp result(response), do: JSON.decode!(response.resp_body)["result"]

  defp initialize(endpoint) do
    response =
      request(endpoint, nil, 1, "initialize", %{
        protocolVersion: @version,
        capabilities: %{},
        clientInfo: %{name: "fixture", version: "1"}
      })

    assert response.status == 200
    [session] = get_resp_header(response, "mcp-session-id")
    Vxpipe.Gateway.Test.MCPSession.close_on_exit(response)
    session
  end

  defp invoke(endpoint, session, id, name, arguments),
    do: request(endpoint, session, id, "tools/call", %{name: name, arguments: arguments})

  defp request(endpoint, session, id, method, params) do
    conn =
      conn(
        :post,
        "https://localhost/mcp",
        JSON.encode!(%{jsonrpc: "2.0", id: id, method: method, params: params})
      )
      |> put_req_header("authorization", "Bearer synthetic")
      |> put_req_header("content-type", "application/json")
      |> put_req_header("mcp-protocol-version", @version)

    conn = if session, do: put_req_header(conn, "mcp-session-id", session), else: conn
    Endpoint.call(conn, Endpoint.init(endpoint))
  end
end
