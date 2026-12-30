defmodule Vxpipe.CallEngine.PlanStartup.STSActivationTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.{CallInvocation, Flow, FlowCompiler, PlanStartup}
  alias Vxpipe.Providers.MorseCode.STSSession
  alias Vxpipe.Providers.MorseCode.DuplexSTSSession
  alias Vxpipe.Providers.OpenAI.GPTLiveSession
  alias Vxpipe.CallEngine.TestTenantCredentialSource
  alias Vxpipe.Providers.ElevenLabs.RealtimeSession

  test "Live 3 starts one reasoning owner and one speech session with independent credentials" do
    speech = %{
      provider: "fish_audio",
      model: "live-3",
      credential_name: "speech",
      options: %{voice: "1c8ce946e6c847e6a3b32a88cce2a1e4"}
    }

    llm = %{provider: "openai", model: "gpt-6-luna", credential_name: "reasoning"}
    plan = compile_plan(%{speech_to_speech: speech, llm: llm})
    adapter = Vxpipe.Providers.FishAudio.LiveSession

    bindings = %{
      {"tenant-sts", "fish_audio", "speech"} => %{"api_key" => "fish-speech-marker"},
      {"tenant-sts", "openai", "reasoning"} => %{"api_key" => "reasoning-marker"}
    }

    settings =
      options()
      |> Keyword.put(:owner, self())
      |> Keyword.put(
        :agent_runtime,
        Application.fetch_env!(:vxpipe_call_engine, Vxpipe.CallEngine.Application)
        |> Keyword.fetch!(:agent_runtime)
      )
      |> Keyword.put(:credential_source, {TestTenantCredentialSource, {self(), bindings}})
      |> Keyword.put(:speech_to_speech, providers: %{adapter => [enabled: true]})

    assert :ok = PlanStartup.validate(plan, settings)
    assert {:ok, startup} = PlanStartup.new(plan, settings)
    assert {^adapter, public} = startup.speech_to_speech.provider
    assert public[:model] == "live-3"
    assert startup.speech_to_speech.usage_provider.model == "live-3"
    assert startup.agent_activation[:usage_provider].model == "gpt-6-luna"
    assert is_nil(startup.speech_to_speech.tool_registry)
    assert is_nil(startup.speech_to_speech.remote_mcp)
    assert is_nil(startup.text_to_speech)
    assert Enum.all?(startup.speech_to_text_runtimes, fn {_, runtime} -> is_nil(runtime) end)
    config = startup.speech_to_speech.provider_private[:config]
    assert config.api_key == "fish-speech-marker"
    refute Map.has_key?(config, :tools)
    refute Map.has_key?(config, :system_prompt)
    refute inspect(startup.speech_to_speech) =~ "fish-speech-marker"

    for binding <- Map.keys(bindings) do
      missing =
        Keyword.put(
          settings,
          :credential_source,
          {TestTenantCredentialSource, {self(), Map.delete(bindings, binding)}}
        )

      assert {:error, _} = PlanStartup.new(plan, missing)
    end

    broken = put_in(plan.participants["assistant"].capabilities.llm, nil)

    assert {:error, %{details: %{"path" => ["participants", "assistant", "capabilities", "llm"]}}} =
             PlanStartup.validate(broken, settings)
  end

  test "Fish Realtime uses only the Fish key with no separate LLM, recognition or synthesis" do
    selection = %{
      provider: "fish_audio",
      credential_name: "speech",
      model: "realtime-1-mini",
      options: %{voice: "2321552f1b0d4120b89e59a108bfa9d7"}
    }

    plan =
      compile_plan(%{
        speech_to_speech: selection,
        llm: %{provider: "openai", model: "gpt-6-luna"}
      })

    bindings = %{{"tenant-sts", "fish_audio", "speech"} => %{"api_key" => "fish-tenant-marker"}}
    adapter = Vxpipe.Providers.FishAudio.RealtimeSession

    settings =
      options()
      |> Keyword.put(:credential_source, {TestTenantCredentialSource, {self(), bindings}})
      |> Keyword.put(:speech_to_speech, providers: %{adapter => [enabled: true]})

    assert :ok = PlanStartup.validate(plan, settings)
    assert {:ok, startup} = PlanStartup.new(plan, settings)
    assert {^adapter, public} = startup.speech_to_speech.provider
    assert public[:model] == selection.model and public[:voice] == selection.options.voice
    assert startup.speech_to_speech.usage_provider.model == selection.model
    assert is_nil(startup.agent_activation) and is_nil(startup.text_to_speech)
    assert Enum.all?(startup.speech_to_text_runtimes, fn {_, runtime} -> is_nil(runtime) end)
    config = Keyword.fetch!(startup.speech_to_speech.provider_private, :config)
    assert config.api_key == "fish-tenant-marker"
    assert config.system_prompt =~ "Answer briefly."
    refute inspect({config, startup, public}) =~ "fish-tenant-marker"

    for opts <- [
          %{voice: "marin"},
          %{voice: "9A9CF47702DA476AA4629E2506D4A857"},
          %{turn_control: "external"},
          %{llm: "user"}
        ] do
      assert {:error, _} = compile_result(%{speech_to_speech: %{selection | options: opts}})
    end
  end

  for model <- ["eleven_realtime_v1_mini", "eleven_realtime_v1_max"] do
    test "ElevenLabs #{model} starts with native turn detection and no local STT or VAD" do
      model = unquote(model)

      plan =
        compile_plan(%{
          speech_to_speech: %{provider: "elevenlabs", model: model, options: %{}}
        })

      bindings =
        %{{"tenant-sts", "elevenlabs", "default"} => %{"api_key" => "elevenlabs-tenant-marker"}}

      settings = [
        credential_source: {TestTenantCredentialSource, {self(), bindings}},
        speech_to_text: [providers: %{}],
        text_to_speech: [providers: %{}],
        speech_to_speech: [providers: %{RealtimeSession => [enabled: true]}]
      ]

      assert :ok = PlanStartup.validate(plan, settings)
      assert {:ok, startup} = PlanStartup.new(plan, settings)
      assert {RealtimeSession, public} = startup.speech_to_speech.provider
      assert public == [model: model, voice: "brian", turn_control: "provider"]
      assert startup.agent_activation == nil
      assert startup.text_to_speech == nil
      assert Enum.all?(startup.speech_to_text_runtimes, fn {_key, runtime} -> is_nil(runtime) end)
      assert startup.speech_to_speech.usage_provider.name == "elevenlabs"
      assert startup.speech_to_speech.usage_provider.model == model

      assert {:ok, descriptor} = RealtimeSession.configure(public)

      assert descriptor.settings == %{
               model: model,
               voice: "brian",
               turn_control: "provider",
               input_sample_rate: 24_000,
               output_sample_rate: 24_000
             }

      assert descriptor.input_format.sample_rate == 24_000
      assert descriptor.format.sample_rate == 24_000
      assert descriptor.endpointing == :provider_semantic
      assert descriptor.speech_start?
      assert descriptor.turn_control_supported == ["provider"]
      assert descriptor.response_start?
      assert descriptor.input_transcript?
      assert descriptor.output_transcript?
      assert descriptor.output_shape == :turns
      assert descriptor.output_settlement == :transcript_end
      assert descriptor.barge_in == :room
      assert descriptor.continuity == :none
      assert descriptor.hold == :stop
      assert descriptor.tool_cancellation?
      refute descriptor.history_reconciliation?

      refute Vxpipe.CallEngine.Speech.STSInput.supported?(descriptor, %{
               operation: {:input_activity, :started}
             })

      config = Keyword.fetch!(startup.speech_to_speech.provider_private, :config)
      assert config.api_key == "elevenlabs-tenant-marker"
      assert {:ok, shared} = Vxpipe.AgentRuntime.Prompt.load(:shared)
      assert config.system_prompt == shared.text <> "\n\nAnswer briefly."
      assert config.tools == []
      refute inspect(startup) =~ "tenant-marker"

      for provider_settings <- [[vad: true]] do
        disabled =
          Keyword.put(settings, :speech_to_speech,
            providers: %{RealtimeSession => provider_settings}
          )

        assert {:error, _error} = PlanStartup.validate(plan, disabled)
      end
    end
  end

  test "ElevenLabs STS rejects external turn control, local VAD and private public options" do
    for public <- [
          %{turn_control: "external"},
          %{turn_control: "hybrid"},
          %{vad: true},
          %{silero: true},
          %{api_key: "private-marker"},
          %{system_prompt: "override"},
          %{tools: []},
          %{input_sample_rate: 16_000},
          %{wire_module: "unsupported"}
        ] do
      assert {:error, _error} =
               compile_result(%{
                 speech_to_speech: %{
                   provider: "elevenlabs",
                   model: "eleven_realtime_v1_mini",
                   options: public
                 }
               })
    end

    for selection <- [
          %{provider: "elevenlabs", model: "unknown"},
          %{provider: "elevenlabs", model: "eleven_realtime_v1_mini", vad: true},
          %{
            provider: "elevenlabs",
            model: "eleven_realtime_v1_mini",
            provider_options: %{vad: true}
          }
        ] do
      assert {:error, _error} = compile_result(%{speech_to_speech: selection})
    end
  end

  test "Duplex resolves the saved key, greeting, language and provider turn policy before connecting" do
    provider = Vxpipe.Providers.Google.DuplexSession
    bindings = %{{"tenant-sts", "google", "default"} => %{"api_key" => "google-tenant-marker"}}

    settings =
      options()
      |> Keyword.put(:credential_source, {TestTenantCredentialSource, {self(), bindings}})
      |> Keyword.put(:speech_to_speech, providers: %{provider => [enabled: true]})

    speech = %{
      provider: "google",
      model: "gemini-live-duplex-1",
      options: %{voice: "Fola", turn_control: "provider"}
    }

    for {first, opening} <- [
          {%{mode: "wait_for_input"}, nil},
          {%{mode: "fixed", text: "Hello!"}, {:fixed, "Hello!"}},
          {%{mode: "generated"}, :generated}
        ] do
      assert {:ok, plan} = compile_result(%{speech_to_speech: speech}, %{}, first)
      assert :ok = PlanStartup.validate(plan, settings)
      assert {:ok, startup} = PlanStartup.new(plan, settings)
      assert {^provider, public} = startup.speech_to_speech.provider
      assert {:ok, descriptor} = provider.configure(public)
      assert descriptor.barge_in == :provider
      assert descriptor.output_shape == :continuous
      config = Keyword.fetch!(startup.speech_to_speech.provider_private, :config)
      assert config.opening == opening
      assert config.language == "en-US"
      assert config.voice == "Fola"
      assert config.headers == [{"x-goog-api-key", "google-tenant-marker"}]
      assert config.system_prompt =~ "Answer briefly."
      assert startup.speech_to_speech.usage_provider.model == speech.model
      refute inspect(startup) =~ "tenant-marker"
    end

    assert {:error, _} =
             compile_result(%{
               speech_to_speech: put_in(speech, [:options, :turn_control], "external")
             })
  end

  for id <- ~w(gemini-3.8-live gemini-4-live gemini-live-1) do
    test "#{id} starts from the saved Google key with validated public speech options" do
      model = unquote(id)

      plan =
        compile_plan(%{
          speech_to_speech: %{
            provider: "google",
            model: model,
            options: %{voice: "Kore", turn_control: "provider"}
          }
        })

      provider = Vxpipe.Providers.Google.STSSession
      bindings = %{{"tenant-sts", "google", "default"} => %{"api_key" => "google-tenant-marker"}}

      settings =
        options()
        |> Keyword.put(:credential_source, {TestTenantCredentialSource, {self(), bindings}})
        |> Keyword.put(:speech_to_speech, providers: %{provider => [enabled: true]})

      assert :ok = PlanStartup.validate(plan, settings)
      assert {:ok, startup} = PlanStartup.new(plan, settings)
      assert {^provider, public} = startup.speech_to_speech.provider

      assert public == [
               model: model,
               voice: "Kore",
               turn_control: "provider",
               response_start?: true
             ]

      assert {:ok, descriptor} = provider.configure(public)
      assert descriptor.input_format.sample_rate == 16_000
      assert descriptor.format.sample_rate == 24_000
      assert descriptor.barge_in == :room
      assert startup.agent_activation == nil
      config = Keyword.fetch!(startup.speech_to_speech.provider_private, :config)
      assert config.model == model
      assert config.api_key == "google-tenant-marker"
      assert {:ok, shared} = Vxpipe.AgentRuntime.Prompt.load(:shared)
      assert config.system_prompt == shared.text <> "\n\nAnswer briefly."
      refute inspect(startup) =~ "tenant-marker"

      disabled =
        Keyword.put(settings, :speech_to_speech, providers: %{provider => [enabled: false]})

      assert :ok = PlanStartup.validate(plan, disabled)
    end
  end

  test "configured Gemini rejects unknown models and private or unsupported speech options" do
    for {model, public} <- [
          {"gemini-other", %{}},
          {"gemini-3.8-live", %{api_key: "private-marker"}},
          {"gemini-3.8-live", %{system_prompt: "override"}},
          {"gemini-3.8-live", %{turn_control: "hybrid"}}
        ] do
      assert {:error, _error} =
               compile_result(%{
                 speech_to_speech: %{provider: "google", model: model, options: public}
               })
    end
  end

  for id <- ~w(gpt-live-1 gpt-live-1.1 gpt-live-1.2) do
    test "OpenAI #{id} starts from one saved API key and the default backend model" do
      model = unquote(id)

      plan =
        compile_plan(%{speech_to_speech: %{provider: "openai", model: model, options: %{}}})

      bindings = %{{"tenant-sts", "openai", "default"} => %{"api_key" => "openai-tenant-marker"}}

      settings =
        options()
        |> Keyword.put(:credential_source, {TestTenantCredentialSource, {self(), bindings}})
        |> Keyword.put(:speech_to_speech, providers: %{GPTLiveSession => [enabled: true]})

      assert :ok = PlanStartup.validate(plan, settings)
      assert {:ok, startup} = PlanStartup.new(plan, settings)
      assert {GPTLiveSession, public} = startup.speech_to_speech.provider
      assert public[:model] == model
      assert public[:backend_model] == if(model == "gpt-live-1", do: "gpt-5", else: "gpt-6-luna")
      refute inspect(startup) =~ "tenant-marker"
    end
  end

  test "morse STS resolves an agent runtime without a text model" do
    plan =
      compile_plan(%{
        speech_to_speech: %{provider: "morse_code", model: "morse", options: %{}}
      })

    assert {:ok, startup} = PlanStartup.new(plan, options())
    assert startup.agent_activation == nil
    assert startup.text_to_speech == nil
    assert {STSSession, public} = startup.speech_to_speech.provider
    assert public[:turn_control] in [nil, "provider"]
    refute Map.has_key?(startup.speech_to_speech, :output_speech_to_text)
    refute inspect(startup) =~ "private-marker"
    refute inspect(startup) =~ "Answer briefly."

    assert {:ok, shared} = Vxpipe.AgentRuntime.Prompt.load(:shared)

    assert Keyword.fetch!(startup.speech_to_speech.provider_private, :activation).system_prompt ==
             shared.text <> "\n\nAnswer briefly."
  end

  test "compiled STS activation retains only configured host tools, without another model" do
    plan =
      compile_plan(
        %{speech_to_speech: %{provider: "morse_code", model: "morse", options: %{}}},
        %{"test_agent_tool" => %{type: "host", tool: "test_agent_tool"}}
      )

    assert {:ok, startup} = PlanStartup.new(plan, options())
    assert startup.agent_activation == nil
    activation = Keyword.fetch!(startup.speech_to_speech.provider_private, :activation)
    assert [tool] = activation.tools
    definition = Vxpipe.CallEngine.TestAgentTool.definition()

    assert tool == %{
             name: definition.name,
             description: definition.description,
             input_schema: definition.parameters
           }

    registry = startup.speech_to_speech.tool_registry

    assert {:ok, descriptor} =
             Vxpipe.AgentRuntime.ToolRegistry.resolve(registry, tool.name, %{"value" => "example"})

    assert descriptor.binding.handler == {:host, Vxpipe.CallEngine.TestAgentTool}
    refute inspect(startup) =~ "InvocationBinding"

    refute inspect(startup) =~ definition.description
    refute inspect(startup) =~ "Answer briefly."
  end

  test "the morse-duplex model resolves a duplex STS and declares its facts" do
    plan =
      compile_plan(%{
        speech_to_speech: %{provider: "morse_code", model: "morse-duplex", options: %{}}
      })

    assert :ok = PlanStartup.validate(plan, options())
    assert {:ok, startup} = PlanStartup.new(plan, options())
    assert {DuplexSTSSession, public} = startup.speech_to_speech.provider

    assert {:ok, descriptor} = DuplexSTSSession.configure(public)
    assert descriptor.response_start?
    assert descriptor.output_shape == :continuous
    assert descriptor.barge_in == :provider
    assert descriptor.continuity == :history_reseed
    assert descriptor.hold == :mute
  end

  test "a morse-duplex flow rejects test-only clock and yield options" do
    for options <- [%{"clock" => "manual"}, %{"yield?" => false}] do
      assert {:error, error} =
               compile_result(%{
                 speech_to_speech: %{
                   provider: "morse_code",
                   model: "morse-duplex",
                   options: options
                 }
               })

      assert error.code in [:invalid_flow, :unsupported_call_plan]
    end
  end

  test "an unknown morse speech-to-speech model is rejected" do
    assert {:error, error} =
             compile_result(%{
               speech_to_speech: %{provider: "morse_code", model: "morse-realtime", options: %{}}
             })

    assert error.code in [:invalid_flow, :unsupported_call_plan]
  end

  test "an incomplete or inconsistent transcript pin is rejected before media" do
    speech = %{provider: "morse_code", model: "morse-duplex"}

    assert {:ok, plan} =
             compile_result(%{speech_to_speech: speech}, %{}, %{mode: "wait_for_input"},
               transcript_policy: :selected
             )

    sources = plan.transcript_sources
    assert sources.caller == :sts
    assert :ok = PlanStartup.validate(plan, options())
    assert {:ok, _} = PlanStartup.new(plan, options())

    for forged <- [
          Map.put(plan, :transcript_policy, :unknown),
          %{plan | entry_receiver: plan.entry_caller},
          put_in(plan.participants["assistant"].transfers, nil),
          put_in(plan.participants["assistant"].keypad_actions, :invalid),
          %{plan | phone_handler: :invalid},
          Map.delete(plan, :transcript_policy),
          Map.put(plan, :transcript_sources, nil),
          Map.delete(plan, :transcript_sources),
          Map.put(plan, :transcript_sources, Map.from_struct(sources)),
          Map.put(plan, :transcript_sources, %{sources | entry_caller: "assistant"}),
          Map.put(plan, :transcript_sources, %{sources | caller: :human_stt}),
          Map.put(plan, :transcript_sources, %{sources | outputs: %{}}),
          Map.put(plan, :transcript_sources, %{sources | outputs: %{"assistant" => :agent_stt}}),
          put_in(plan.participants["assistant"].flow_key, "other"),
          put_in(
            plan.participants["assistant"].participant_id,
            plan.participants["caller"].participant_id
          ),
          put_in(plan.participants["caller"].participant_id, "")
        ] do
      assert {:error, %{code: :unsupported_call_plan}} = PlanStartup.validate(forged, options())
      assert {:error, %{code: :unsupported_call_plan}} = PlanStartup.new(forged, options())
    end
  end

  test "a selected caller alias is resolved with its language and must keep the bound credential" do
    speech = %{provider: "morse_code", model: "morse"}

    stt = %{
      provider: "deepgram",
      model: "flux",
      languages: ["en"],
      credential_name: "caller",
      options: %{encoding: "linear16", sample_rate: 16_000}
    }

    assert {:ok, plan} =
             compile_result(%{speech_to_speech: speech}, %{}, %{mode: "wait_for_input"},
               transcript_policy: :selected,
               defaults: %{speech_to_text: stt}
             )

    assert plan.transcript_sources.caller == :human_stt
    assert plan.participants["caller"].capabilities.speech_to_text.model == "flux"

    identity = %{
      "scope" => "tenant",
      "id" => "deepgram-credential",
      "tenant_key" => plan.tenant_id
    }

    selected = %{plan | credential_bindings: %{{"deepgram", "caller"} => identity}}
    credentials = %{{plan.tenant_id, "deepgram", "caller"} => %{"api_key" => "test-only"}}

    settings =
      options()
      |> Keyword.put(:credential_source, {TestTenantCredentialSource, {self(), credentials}})
      |> Keyword.put(
        :speech_to_text,
        Vxpipe.CallEngine.PlanStartup.InlineActivationFixture.options()[:speech_to_text]
      )

    assert :ok = PlanStartup.validate(selected, settings)
    assert {:ok, startup} = PlanStartup.new(selected, settings)
    caller_id = selected.participants["caller"].participant_id

    runtime =
      Vxpipe.CallEngine.SpeechRecognizerTestConfig.native(
        Map.fetch!(startup.speech_to_text_runtimes, caller_id)
      )

    assert {Vxpipe.Providers.Deepgram.STTSession, public} = runtime.provider
    assert public[:model] == "flux-general-en"

    assert {:error, _} =
             PlanStartup.validate(
               selected,
               Keyword.put(settings, :speech_to_text, providers: :invalid)
             )

    assert {:error, _} = PlanStartup.new(selected, Keyword.delete(settings, :credential_source))

    assert {:error, _} =
             PlanStartup.new(
               %{
                 selected
                 | credential_bindings: %{{"deepgram", "caller"} => %{identity | "id" => "other"}}
               },
               settings
             )

    for invalid <- [
          %{selected | credential_bindings: %{}},
          %{
            selected
            | credential_bindings: %{
                {"deepgram", "caller"} => %{identity | "tenant_key" => "other"}
              }
          },
          put_in(selected.participants["caller"].capabilities.speech_to_text, nil),
          put_in(
            selected.participants["caller"].capabilities.speech_to_text.credential_name,
            "other"
          )
        ] do
      assert {:error, _} = PlanStartup.validate(invalid, settings)
    end
  end

  defp compile_plan(agent_caps, tools \\ %{}) do
    case compile_result(agent_caps, tools) do
      {:ok, plan} -> plan
      {:error, error} -> flunk("plan failed: #{inspect(error)}")
    end
  end

  defp compile_result(
         agent_caps,
         tools \\ %{},
         first \\ %{mode: "wait_for_input"},
         compile_options \\ []
       ) do
    {defaults, compile_options} = Keyword.pop(compile_options, :defaults, %{})

    source = %{
      schema_version: Flow.schema_version(),
      name: "STS activation",
      incoming_call: %{caller: "caller", handled_by: "assistant"},
      defaults: %{model_type: "speech_to_speech", capabilities: defaults},
      participants: %{
        "caller" => %{
          type: "human",
          connection: %{service: "web", mode: "receive", admission: "start_call"}
        },
        "assistant" => %{
          type: "agent",
          prompt: "Answer briefly.",
          first_message: first,
          tools: tools,
          transfers: [],
          capabilities: agent_caps
        }
      }
    }

    with {:ok, flow} <- Flow.new(source, resource_id: "sts", revision: 1),
         {:ok, invocation} <-
           CallInvocation.new(
             %{flow: %{id: "sts", revision: 1}, transport: %{type: "web"}},
             tenant_id: "tenant-sts",
             actor_id: "operator-sts"
           ),
         {:ok, plan} <-
           FlowCompiler.compile(
             flow,
             invocation,
             %{
               host_tools: %{
                 "test_agent_tool" => Vxpipe.CallEngine.TestAgentTool,
                 "echo_context" => Vxpipe.CallEngine.STSContextTool
               }
             },
             compile_options
           ) do
      {:ok, plan}
    end
  end

  defp options do
    [
      speech_to_text: [
        providers: %{
          Vxpipe.CallEngine.Provider.MorseCodeSTT.Session => [enabled: true, media_ingress: []],
          Vxpipe.Providers.MorseCode.STTSession => [enabled: true, media_ingress: []]
        }
      ],
      text_to_speech: [
        providers: %{}
      ],
      speech_to_speech: [
        providers: %{
          STSSession => [enabled: true],
          DuplexSTSSession => [enabled: true]
        }
      ]
    ]
  end
end
