defmodule Vxpipe.Persistence.TestTenantVoiceFixture do
  @moduledoc false

  import ExUnit.Assertions

  alias Vxpipe.Calls.{Administration, ProviderCredentials}

  alias Vxpipe.Persistence.{
    CallStore,
    CredentialKeyring,
    CredentialStore,
    FlowStore,
    ProviderCredentialStore,
    Repo
  }

  def new do
    {:ok, keyring} =
      CredentialKeyring.new("inline-v1", %{"inline-v1" => :crypto.strong_rand_bytes(32)})

    options = [
      credential_repository: {CredentialStore, Repo},
      flow_repository: {FlowStore, Repo},
      call_repository: {CallStore, Repo},
      provider_credential_repository: {ProviderCredentialStore, [repo: Repo, keyring: keyring]},
      registries: %{host_tools: %{}}
    ]

    {:ok, tenant, issued} =
      Administration.bootstrap_tenant("Inline voice tenant", [:calls], options)

    {:ok, other, _} = Administration.bootstrap_tenant("Unprovisioned tenant", [:calls], options)
    {:ok, principal} = Administration.authenticate(tenant.key, issued.secret, :calls, options)

    for provider <- ["google", "deepgram"] do
      assert {:ok, _} =
               ProviderCredentials.provision(
                 tenant.key,
                 provider,
                 "default",
                 "api_key",
                 %{"api_key" => provider <> "-inline-private-marker"},
                 options
               )
    end

    [tenant: tenant, other: other, principal: principal, options: options]
  end

  def source do
    %{
      schema_version: "20261128.01",
      name: "Tenant voice",
      incoming_call: %{caller: "caller", handled_by: "assistant"},
      wait_sounds: nil,
      defaults: %{
        model_type: "llm",
        capabilities: %{
          speech_to_text: %{
            provider: "deepgram",
            model: "flux-general-en",
            options: %{encoding: "opus", sample_rate: 48_000}
          },
          llm: %{provider: "google", model: "gemini-3.5-flash-lite"},
          text_to_speech: %{
            provider: "deepgram",
            model: "flux-haley-en",
            options: %{encoding: "linear16", sample_rate: 48_000}
          }
        }
      },
      participants: %{
        "caller" => %{
          type: "human",
          connection: %{service: "web", mode: "receive", admission: "start_call"}
        },
        "assistant" => %{
          type: "agent",
          prompt: "Answer briefly.",
          first_message: %{mode: "wait_for_input"},
          tools: %{},
          transfers: []
        }
      }
    }
  end
end
