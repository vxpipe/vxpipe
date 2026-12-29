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
