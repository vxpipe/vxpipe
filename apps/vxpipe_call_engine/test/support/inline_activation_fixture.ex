defmodule Vxpipe.CallEngine.PlanStartup.InlineActivationFixture do
  @moduledoc false
  alias Vxpipe.CallEngine.{CallInvocation, Flow, FlowCompiler}
  alias Vxpipe.Providers.Deepgram.TTSSession, as: TTSFluxSession
  alias Vxpipe.Providers.Deepgram.STTSession, as: FluxSession
  alias Vxpipe.Providers.Cartesia.TTSSession, as: CartesiaTTSSession
  alias Vxpipe.Providers.ElevenLabs.TTSSession, as: ElevenLabsTTSSession
  alias Vxpipe.CallEngine.TestTenantCredentialSource

  def elevenlabs_plan do
    plan(%{
      provider: "elevenlabs",
      model: "eleven_flash_v2_5",
      options: %{voice: "JBFqnCBsd6RMkjVDRZzb", sample_rate: 16_000}
    })
  end

  def elevenlabs_options do
    options = options()

    {TestTenantCredentialSource, {observer, bindings}} =
      Keyword.fetch!(options, :credential_source)

    bindings =
      Map.put(bindings, {"tenant-inline", "elevenlabs", "default"}, %{
        "api_key" => "synthetic-elevenlabs-private-marker"
      })

    options
    |> Keyword.put(:credential_source, {TestTenantCredentialSource, {observer, bindings}})
    |> Keyword.put(:text_to_speech,
      providers: %{ElevenLabsTTSSession => [enabled: true, maximum_requests: 4]}
    )
  end

  def cartesia_plan do
    plan(%{
      provider: "cartesia",
      model: "sonic-3.6",
      options: %{voice: "db6b0ed5-d5d3-463d-ae85-518a07d3c2b4", sample_rate: 16_000}
    })
  end

  def cartesia_options do
    options = options()

    {TestTenantCredentialSource, {observer, bindings}} =
      Keyword.fetch!(options, :credential_source)

    bindings =
      Map.put(bindings, {"tenant-inline", "cartesia", "default"}, %{
        "api_key" => "synthetic-cartesia-private-marker"
      })

    options
    |> Keyword.put(:credential_source, {TestTenantCredentialSource, {observer, bindings}})
    |> Keyword.put(:text_to_speech,
      providers: %{CartesiaTTSSession => [enabled: true, maximum_requests: 4]}
    )
  end

  def options do
    settings = Application.fetch_env!(:vxpipe_call_engine, Vxpipe.CallEngine.Application)

    bindings = %{
      {"tenant-inline", "google", "default"} => %{"api_key" => "google-tenant-private-marker"},
      {"tenant-inline", "deepgram", "default"} => %{"api_key" => "deepgram-tenant-private-marker"}
    }

    [
      owner: self(),
      credential_source: {TestTenantCredentialSource, {self(), bindings}},
      agent_runtime:
        settings
        |> Keyword.fetch!(:agent_runtime)
        |> Keyword.put(:model_provider_options, api_key: "retired-private-marker"),
      speech_to_text: [
        providers: %{
          FluxSession => [
            enabled: true,
            wire_options: [],
            media_ingress: [
              maximum_frames: 50,
              maximum_bytes: 262_144,
              maximum_age_ms: 2_000,
              maximum_consecutive_overflows: 5
            ]
          ]
        }
      ],
      text_to_speech: [
        providers: %{
          TTSFluxSession => [
            enabled: true,
            wire_options: [],
            maximum_requests: 4
          ]
        }
      ]
    ]
  end

  def plan(
        tts_selection \\ %{
          provider: "deepgram",
          model: "flux",
          options: %{voice: "haley"}
        },
        stt_selection \\ %{
          provider: "deepgram",
          model: "flux-general-en",
          options: %{encoding: "opus", sample_rate: 48_000}
        }
      ) do
    source = %{
      schema_version: Flow.schema_version(),
      incoming_call: %{caller: "caller", handled_by: "assistant"},
      wait_sounds: nil,
      defaults: %{
        model_type: "llm",
        capabilities: %{
          speech_to_text: stt_selection,
          llm: %{
            provider: "google",
            model: "gemini-2.5-flash",
            options: %{temperature: 0.2}
          },
          text_to_speech: tts_selection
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

    {:ok, flow} = Flow.new(source, resource_id: "activation", revision: 1)

    {:ok, invocation} =
      CallInvocation.new(
        %{flow: %{id: "activation", revision: 1}, transport: %{type: "web"}},
        tenant_id: "tenant-inline",
        actor_id: "operator-inline"
      )

    {:ok, plan} = FlowCompiler.compile(flow, invocation, %{host_tools: %{}})
    plan
  end
end
