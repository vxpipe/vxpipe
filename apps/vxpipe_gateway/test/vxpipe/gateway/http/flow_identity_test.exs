defmodule Vxpipe.Gateway.HTTP.FlowIdentityTest do
  use ExUnit.Case, async: true
  import Plug.Conn
  import Plug.Test
  alias Vxpipe.Calls.{Administration, Flows, TestMemoryRepository}
  alias Vxpipe.Gateway.HTTP.Endpoint

  setup do
    repository = start_supervised!(TestMemoryRepository)

    options = [
      credential_repository: {TestMemoryRepository, repository},
      flow_repository: {TestMemoryRepository, repository},
      provider_credential_repository: {__MODULE__, nil},
      registries: %{host_tools: %{}}
    ]

    {:ok, tenant, key} = Administration.bootstrap_tenant("HTTP identity", [:admin], options)
    {:ok, other, _} = Administration.bootstrap_tenant("Other tenant", [:admin], options)

    endpoint =
      Endpoint.init(
        flow_reads: [enabled: true, calls_options: options],
        flow_authoring: [enabled: true, backend: {Vxpipe.Gateway.FlowAuthoring, options}]
      )

    %{
      options: options,
      endpoint: endpoint,
      tenant: tenant,
      other: other,
      key: key,
      path: "/api/tenants/#{tenant.key}/flows"
    }
  end

  test "PUT cannot allocate a client-selected ID, including a well-formed UUID", ctx do
    for id <- ["new", "999999999", "11111111-1111-4111-8111-111111111111"] do
      response = request(ctx, :put, ctx.path <> "/" <> id, %{"flow_definition" => source()})
      assert response.status == 404
      assert JSON.decode!(response.resp_body)["error"]["code"] == "flow_not_found"
      assert {:error, :not_found} = Flows.fetch(ctx.tenant.key, id, 1, ctx.options)
    end
  end

  test "POST generates identity, PUT only appends within its tenant, and bodies cannot assign IDs",
       ctx do
    for field <- ["id", "public_id", "flow_id"] do
      for {method, suffix} <- [{:post, ""}, {:put, "/new"}] do
        assert request(ctx, method, ctx.path <> suffix, %{
                 "flow_definition" => source(),
                 field => "11111111-1111-4111-8111-111111111111"
               }).status == 400
      end
    end

    created = request(ctx, :post, ctx.path, %{"flow_definition" => source()})
    assert created.status == 201, created.resp_body
    first = JSON.decode!(created.resp_body)["flow"]
    id = first["flow_id"]
    assert id =~ ~r/\A[1-9][0-9]*\z/

    updated =
      request(ctx, :put, ctx.path <> "/" <> id, %{
        "flow_definition" => Map.put(source(), "name", "Updated")
      })

    assert updated.status == 201
    assert JSON.decode!(updated.resp_body)["flow"]["flow_id"] == id
    assert JSON.decode!(updated.resp_body)["flow"]["revision"] == 2
    assert {:ok, first_revision} = Flows.fetch(ctx.tenant.key, id, 1, ctx.options)
    assert first_revision.source == source()
    {:ok, foreign} = Flows.save(ctx.other.key, source(), ctx.options)

    assert request(ctx, :put, ctx.path <> "/" <> foreign.flow_id, %{"flow_definition" => source()}).status ==
             404

    assert {:error, :not_found} =
             Flows.fetch(ctx.tenant.key, foreign.flow_id, 1, ctx.options)
  end

  test "Live 3 saves an incomplete draft, then publishes and reopens with its own LLM", ctx do
    speech = %{
      "provider" => "fish_audio",
      "model" => "live-3",
      "options" => %{"voice" => "1c8ce946e6c847e6a3b32a88cce2a1e4"}
    }

    definition =
      source()
      |> put_in(["defaults"], %{
        "model_type" => "speech_to_speech",
        "capabilities" => %{"speech_to_speech" => speech}
      })
      |> put_in(["participants", "assistant", "capabilities"], %{})

    saved = request(ctx, :post, ctx.path, %{"flow_definition" => definition})
    assert saved.status == 201, saved.resp_body
    id = JSON.decode!(saved.resp_body)["flow"]["flow_id"]
    path = ctx.path <> "/" <> id
    missing = request(ctx, :post, path <> "/revisions/1/publish", %{})
    assert missing.status == 409, missing.resp_body

    assert [%{"code" => "missing_model_selection", "path" => ["defaults", "capabilities", "llm"]}] =
             JSON.decode!(missing.resp_body)["error"]["validation_errors"]

    llm = %{"provider" => "openai", "model" => "gpt-6-luna"}
    complete = put_in(definition, ["defaults", "capabilities", "llm"], llm)
    updated = request(ctx, :put, path, %{"flow_definition" => complete})
    assert updated.status == 201, updated.resp_body
    published = request(ctx, :post, path <> "/revisions/2/publish", %{})
    assert published.status == 200, published.resp_body
    reopened = request(ctx, :get, path <> "?revision=2", %{})
    assert reopened.status == 200
    flow = JSON.decode!(reopened.resp_body)["flow"]
    assert flow["published_revision"] == 2

    assert get_in(flow, ["flow_definition", "defaults", "capabilities"]) == %{
             "llm" => llm,
             "speech_to_speech" => speech
           }
  end

  for {provider, original, upgrades, options} <- [
        {"fish_audio", "realtime-1-mini", [], %{"voice" => "2321552f1b0d4120b89e59a108bfa9d7"}},
        {"openai", "gpt-live-1", ~w(gpt-live-1.1 gpt-live-1.2),
         %{"voice" => "cedar", "backend_model" => "gpt-6-luna"}},
        {"google", "gemini-3.8-live", ~w(gemini-4-live gemini-live-1 gemini-live-duplex-1),
         %{"voice" => "Puck", "turn_control" => "provider"}}
      ] do
    test "#{provider} speech upgrades publish explicitly and keep earlier revisions pinned",
         ctx do
      selections =
        for model <- unquote([original | upgrades]) do
          %{
            "provider" => unquote(provider),
            "model" => model,
            "options" => unquote(Macro.escape(options))
          }
        end

      id =
        selections
        |> Enum.with_index(1)
        |> Enum.reduce(nil, fn {selection, revision}, id ->
          definition =
            source()
            |> put_in(["defaults", "model_type"], "speech_to_speech")
            |> put_in(["defaults", "capabilities", "speech_to_speech"], selection)

          {method, path} = if id, do: {:put, ctx.path <> "/" <> id}, else: {:post, ctx.path}
          saved = request(ctx, method, path, %{"flow_definition" => definition})
          assert saved.status == 201, saved.resp_body

          assert %{"flow" => %{"flow_id" => flow_id, "revision" => ^revision}} =
                   JSON.decode!(saved.resp_body)

          published =
            request(ctx, :post, "#{ctx.path}/#{flow_id}/revisions/#{revision}/publish", %{})

          assert published.status == 200, published.resp_body
          flow_id
        end)

      for {selection, revision} <- Enum.with_index(selections, 1) do
        reopened = request(ctx, :get, "#{ctx.path}/#{id}?revision=#{revision}", %{})
        assert reopened.status == 200, reopened.resp_body
        flow = JSON.decode!(reopened.resp_body)["flow"]
        assert flow["revision"] == revision
        assert flow["published_revision"] == length(selections)

        assert get_in(flow, ["flow_definition", "defaults", "capabilities", "speech_to_speech"]) ==
                 selection
      end
    end
  end

  def with_active(_context, _tenant, _requirements, operation), do: operation.()

  def resolve(_context, tenant, provider, "default")
      when provider in ~w(openai google fish_audio elevenlabs) do
    {:ok,
     %Vxpipe.Calls.ResolvedProviderCredential{
       credential: %Vxpipe.Calls.ProviderCredential{
         id: "speech-" <> provider,
         tenant_key: tenant,
         owner: {:tenant, tenant},
         provider: provider,
         name: "default",
         auth_kind: "api_key"
       },
       payload: %{"api_key" => "synthetic-tenant"}
     }}
  end

  defp request(ctx, method, path, body) do
    conn(method, path, JSON.encode!(body))
    |> put_req_header("content-type", "application/json")
    |> put_req_header("authorization", "Bearer " <> ctx.key.secret)
    |> Endpoint.call(ctx.endpoint)
  end

  defp source do
    %{
      "schema_version" => "20261128.01",
      "incoming_call" => %{"caller" => "caller", "handled_by" => "assistant"},
      "defaults" => %{
        "model_type" => "llm",
        "capabilities" => %{
          "speech_to_text" => %{"provider" => "morse_code", "model" => "morse"},
          "llm" => %{"provider" => "fixture", "model" => "test:identity"},
          "text_to_speech" => %{"provider" => "morse_code", "model" => "morse"}
        }
      },
      "participants" => %{
        "caller" => %{
          "type" => "human",
          "connection" => %{"service" => "web", "mode" => "receive", "admission" => "start_call"}
        },
        "assistant" => %{
          "type" => "agent",
          "prompt" => "Help.",
          "capabilities" => %{
            "llm" => %{"provider" => "fixture", "model" => "test:identity"}
          }
        }
      }
    }
  end
end
