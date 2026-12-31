defmodule Vxpipe.CallEngine.Flow.ModelConsumersTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.{CallInvocation, Flow, FlowCompiler}
  alias Vxpipe.CallEngine.Flow.CapabilityRequirements

  test "embedded compilation selects caller STT without installation settings or a policy override" do
    source = put_in(flow_source(), [:defaults, :model_type], "speech_to_speech")
    assert {:ok, flow} = Flow.new(source, resource_id: "flow", revision: 1)

    assert {:ok, invocation} =
             CallInvocation.new(%{flow: %{id: "flow", revision: 1}, transport: %{type: "web"}},
               tenant_id: "tenant",
               actor_id: "actor"
             )

    for options <- [[], [transcript_policy: :legacy]] do
      assert {:ok, plan} =
               Vxpipe.CallEngine.compile_flow(flow, invocation, %{host_tools: %{}}, options)

      assert plan.transcript_policy == :selected
      assert plan.transcript_sources.caller == :human_stt
      assert plan.transcript_sources.outputs == %{"agent" => :sts}
    end
  end

  test "legacy uses Fish input only on agents with delegated replies, including an override" do
    source =
      flow_source()
      |> put_in([:defaults, :model_type], "speech_to_speech")
      |> put_in([:participants, "agent", :transfers], ["specialist"])
      |> put_in([:participants, "specialist"], %{
        type: "agent",
        prompt: "Help.",
        capabilities: %{
          speech_to_speech: %{
            provider: "fish_audio",
            model: "live-3",
            options: %{voice: "1c8ce946e6c847e6a3b32a88cce2a1e4"}
          }
        }
      })

    assert {:ok, flow} = Flow.new(source, resource_id: "flow", revision: 1)
    assert {:ok, sources, false} = CapabilityRequirements.transcript_choices(flow)
    assert sources.entry_caller == "caller"
    assert sources.caller == :human_stt
    assert sources.outputs == %{"agent" => :sts, "specialist" => :sts}

    alias Vxpipe.CallEngine.ResolvedCallPlan.TranscriptSources
    assert {:ok, legacy} = compile_for_policy(flow, [])
    assert {:ok, selected} = compile_for_policy(flow, transcript_policy: :selected)
    assert TranscriptSources.for_agent(legacy, "agent") == {:human_stt, :sts}
    assert TranscriptSources.for_agent(legacy, "specialist") == {:sts, :sts}
    assert TranscriptSources.for_agent(selected, "agent") == {:human_stt, :sts}
    assert TranscriptSources.for_agent(selected, "specialist") == {:human_stt, :sts}
    assert is_nil(TranscriptSources.for_agent(selected, "caller"))
    malformed = put_in(selected.transcript_sources.outputs["agent"], :unknown)
    assert is_nil(TranscriptSources.for_agent(malformed, "agent"))
    assert is_nil(TranscriptSources.for_agent(selected, "absent"))

    assert is_nil(
             TranscriptSources.for_agent(%{selected | transcript_sources: nil}, "specialist")
           )

    native = update_in(source, [:defaults, :capabilities], &Map.delete(&1, :speech_to_text))
    assert {:ok, flow} = Flow.new(native, resource_id: "flow", revision: 2)
    assert {:ok, %{caller: :sts}, true} = CapabilityRequirements.transcript_choices(flow)
  end

  test "a configured caller recognizer cannot mask an unresolved model or enable agent transcription" do
    for selection <- [nil, %{provider: "google", model: "test-input-only"}] do
      source = flow_source() |> put_in([:defaults, :model_type], "speech_to_speech")
      capabilities = source.defaults.capabilities

      fields =
        if selection,
          do: Map.put(capabilities, :speech_to_speech, selection),
          else: Map.delete(capabilities, :speech_to_speech)

      assert {:ok, flow} =
               Flow.new(put_in(source, [:defaults, :capabilities], fields),
                 resource_id: "flow",
                 revision: 1
               )

      if selection do
        assert {:ok, %{outputs: %{"agent" => :none}}, false} =
                 CapabilityRequirements.transcript_choices(flow)
      else
        assert {:error, :invalid_transcript_sources} =
                 CapabilityRequirements.transcript_choices(flow)
      end
    end
  end

  test "inherited and explicit agent types resolve only the active response path" do
    for mode <- [nil, "llm", "speech_to_speech"] do
      source = flow_source()

      agent = %{
        type: "agent",
        prompt: "Help.",
        capabilities: %{speech_to_speech: %{provider: "morse_code", model: "morse-duplex"}}
      }

      agent = if mode, do: Map.put(agent, :model_type, mode), else: agent
      source = put_in(source, [:participants, "agent"], agent)
      assert {:ok, flow} = Flow.new(source, resource_id: "flow", revision: 1)
      assert flow.participants["agent"].capabilities.speech_to_speech.model == "morse-duplex"

      assert {:ok, invocation} =
               CallInvocation.new(%{flow: %{id: "flow", revision: 1}, transport: %{type: "web"}},
                 tenant_id: "tenant",
                 actor_id: "actor"
               )

      assert {:ok, plan} = FlowCompiler.compile(flow, invocation, %{host_tools: %{}})
      caps = plan.participants["agent"].capabilities

      if mode == "speech_to_speech" do
        assert caps.speech_to_speech.model == "morse-duplex"
        assert is_nil(caps.text_to_speech) and is_nil(caps.llm)
      else
        assert caps.text_to_speech.model == "morse"
        assert caps.llm.model == "test"
        assert is_nil(caps.speech_to_speech)
      end
    end
  end

  test "enumerates consumer identity, required missing selections and their editable paths" do
    source =
      update_in(flow_source(), [:defaults, :capabilities], &Map.delete(&1, :text_to_speech))

    assert {:ok, flow} = Flow.new(source, resource_id: "flow", revision: 1)
    uses = CapabilityRequirements.consumers(flow)

    assert Enum.any?(
             uses,
             &match?(
               %{
                 owner: "agent",
                 purpose: :agent_reply,
                 kind: :text_to_speech,
                 status: :required,
                 selection: nil,
                 path: ["defaults", "capabilities", "text_to_speech"]
               },
               &1
             )
           )

    assert Enum.any?(
             uses,
             &match?(%{owner: "caller", kind: :speech_to_text, status: :required}, &1)
           )

    refute Enum.any?(uses, &(&1.owner == "agent" and &1.kind == :speech_to_speech))
  end

  test "incomplete agent paths are editable in source and rejected at compilation and preparation" do
    source =
      update_in(flow_source(), [:defaults, :capabilities], &Map.delete(&1, :text_to_speech))

    assert {:ok, flow} = Flow.new(source, resource_id: "flow", revision: 1)

    assert {:ok, invocation} =
             CallInvocation.new(%{flow: %{id: "flow", revision: 1}, transport: %{type: "web"}},
               tenant_id: "tenant",
               actor_id: "actor"
             )

    assert {:error, %{details: %{"path" => ["defaults", "capabilities", "text_to_speech"]}}} =
             FlowCompiler.compile(flow, invocation, %{host_tools: %{}})

    assert {:ok, complete} = Flow.new(flow_source(), resource_id: "flow", revision: 1)
    assert {:ok, plan} = FlowCompiler.compile(complete, invocation, %{host_tools: %{}})
    agent = plan.participants["agent"]
    incomplete = %{agent | capabilities: %{agent.capabilities | text_to_speech: nil}}
    plan = %{plan | participants: Map.put(plan.participants, "agent", incomplete)}

    assert {:error,
            %{details: %{"path" => ["participants", "agent", "capabilities", "text_to_speech"]}}} =
             Vxpipe.CallEngine.PlanStartup.validate(plan, [])
  end

  test "an unused Decisions selection stays in editable source and out of the call plan" do
    source =
      put_in(flow_source(), [:defaults, :capabilities, :decisions], %{
        provider: "fixture",
        model: "fixture"
      })

    assert {:ok, flow} = Flow.new(source, resource_id: "flow", revision: 1)
    assert flow.default_capabilities.decisions.model == "fixture"

    assert {:ok, invocation} =
             CallInvocation.new(%{flow: %{id: "flow", revision: 1}, transport: %{type: "web"}},
               tenant_id: "t",
               actor_id: "a"
             )

    assert {:ok, plan} = FlowCompiler.compile(flow, invocation, %{host_tools: %{}})
    assert is_nil(plan.decisions)
  end

  test "a supplied native plan rejects turn guardrails even if it supplies Decisions" do
    source = put_in(flow_source(), [:defaults, :model_type], "speech_to_speech")
    assert {:ok, flow} = Flow.new(source, resource_id: "flow", revision: 1)

    assert {:ok, invocation} =
             CallInvocation.new(%{flow: %{id: "flow", revision: 1}, transport: %{type: "web"}},
               tenant_id: "t",
               actor_id: "a"
             )

    assert {:ok, plan} = FlowCompiler.compile(flow, invocation, %{host_tools: %{}})

    guarded_source =
      flow_source()
      |> put_in([:participants, "agent", :guardrails], %{
        after_turn: [
          %{id: "relevant", question: "Was the reply relevant?", required_answer: "yes"}
        ]
      })
      |> put_in([:defaults, :capabilities, :decisions], %{provider: "fixture", model: "fixture"})

    assert {:ok, guarded} = Flow.new(guarded_source, resource_id: "flow", revision: 1)
    actor = %{plan.participants["agent"] | guardrails: guarded.participants["agent"].guardrails}

    plan = %{
      plan
      | decisions: guarded.default_capabilities.decisions,
        participants: Map.put(plan.participants, "agent", actor)
    }

    assert {:error,
            %{details: %{"path" => ["participants", "agent", "guardrails", "after_turn"]}}} =
             Vxpipe.CallEngine.PlanStartup.validate(plan, [])
  end

  test "idle continuation shares the text path even when the idle tool is absent" do
    assert {:ok, flow} = Flow.new(flow_source(), resource_id: "flow", revision: 1)
    uses = CapabilityRequirements.consumers(flow)

    assert for(
             %{owner: "agent", status: :shared, purpose: :caller_idle} = use <- uses,
             do: {use.kind, use.path}
           ) == [
             {:llm, ["defaults", "capabilities", "llm"]},
             {:text_to_speech, ["defaults", "capabilities", "text_to_speech"]}
           ]
  end

  test "human handoff recovery shares the source voice only on a transfer to staff" do
    source =
      flow_source()
      |> put_in([:participants, "staff"], %{
        type: "human",
        description: "Support specialist",
        connection: %{service: "web", mode: "receive", admission: "transfer"}
      })
      |> put_in([:participants, "other"], %{type: "agent", prompt: "Help."})

    for {target, expected} <- [
          {"other", []},
          {"staff", [["defaults", "capabilities", "text_to_speech"]]}
        ] do
      input = put_in(source, [:participants, "agent", :transfers], [target])
      assert {:ok, flow} = Flow.new(input, resource_id: "flow", revision: 1)

      assert for(
               %{owner: "agent", purpose: :transfer_recovery, status: :shared} = use <-
                 CapabilityRequirements.consumers(flow),
               do: use.path
             ) == expected
    end
  end

  test "a supplied plan may only start the effective response family" do
    assert {:ok, flow} = Flow.new(flow_source(), resource_id: "flow", revision: 1)

    assert {:ok, invocation} =
             CallInvocation.new(%{flow: %{id: "flow", revision: 1}, transport: %{type: "web"}},
               tenant_id: "t",
               actor_id: "a"
             )

    assert {:ok, plan} = FlowCompiler.compile(flow, invocation, %{host_tools: %{}})
    agent = plan.participants["agent"]

    capabilities = %{
      agent.capabilities
      | speech_to_speech: flow.default_capabilities.speech_to_speech
    }

    forged = %{
      plan
      | participants: Map.put(plan.participants, "agent", %{agent | capabilities: capabilities})
    }

    assert {:error,
            %{details: %{"path" => ["participants", "agent", "capabilities", "speech_to_speech"]}}} =
             Vxpipe.CallEngine.PlanStartup.validate(forged, [])
  end

  test "only transfer-admitted humans consume a briefing credential and compiled voice" do
    direct = %{
      type: "human",
      connection: %{service: "web", mode: "receive", admission: "start_call"}
    }

    transfer = put_in(direct.connection.admission, "transfer")

    voice = %{
      provider: "deepgram",
      model: "flux-haley-en",
      credential_name: "briefing",
      options: %{encoding: "linear16", sample_rate: 24_000}
    }

    entry = %{
      type: "entry",
      wait_for_key_ms: 1000,
      keypad_actions: %{caller: %{"1" => %{type: "transfer", participant: "staff"}}}
    }

    source = %{
      schema_version: Flow.schema_version(),
      defaults: %{model_type: "llm", capabilities: %{}},
      incoming_call: %{caller: "caller", handled_by: "receiver"},
      participants: %{
        "caller" => direct,
        "receiver" => direct,
        "staff" => transfer,
        "__entry__" => entry
      }
    }

    for {input, path} <- [
          {put_in(source, [:defaults, :capabilities, :text_to_speech], voice),
           ["defaults", "capabilities", "text_to_speech"]},
          {put_in(source, [:participants, "staff", :capabilities], %{text_to_speech: voice}),
           ["participants", "staff", "capabilities", "text_to_speech"]}
        ] do
      assert {:ok, flow} = Flow.new(input, resource_id: "flow", revision: 1)

      assert [[%{owner: "staff", purpose: :staff_briefing, status: :required, path: ^path}]] =
               CapabilityRequirements.credential_groups(flow)

      assert {:ok, invocation} =
               CallInvocation.new(%{flow: %{id: "flow", revision: 1}, transport: %{type: "web"}},
                 tenant_id: "t",
                 actor_id: "a"
               )

      assert {:ok, plan} = FlowCompiler.compile(flow, invocation, %{host_tools: %{}})
      assert plan.participants["staff"].capabilities.text_to_speech.credential_name == "briefing"

      for key <- ["caller", "receiver", "__entry__"],
          do: assert(is_nil(plan.participants[key].capabilities.text_to_speech))
    end

    outgoing =
      source
      |> Map.delete(:incoming_call)
      |> Map.put(:outgoing_call, %{callee: "caller", handled_by: "receiver"})
      |> put_in([:participants, "receiver"], %{
        type: "agent",
        prompt: "Help.",
        model_type: "speech_to_speech",
        capabilities: %{speech_to_speech: %{provider: "morse_code", model: "morse-duplex"}}
      })
      |> put_in([:participants, "caller", :connection], %{
        service: "phone",
        mode: "dial",
        number: "+15550001000"
      })
      |> put_in([:defaults, :capabilities, :text_to_speech], voice)

    assert {:ok, flow} = Flow.new(outgoing, resource_id: "flow", revision: 1)

    assert [[%{owner: "staff", purpose: :staff_briefing}]] =
             CapabilityRequirements.credential_groups(flow)
  end

  test "a supplied plan requires a private briefing voice for staff" do
    source =
      put_in(flow_source(), [:participants, "staff"], %{
        type: "human",
        connection: %{service: "web", mode: "receive", admission: "transfer"}
      })

    assert {:ok, flow} = Flow.new(source, resource_id: "flow", revision: 1)

    assert {:ok, invocation} =
             CallInvocation.new(%{flow: %{id: "flow", revision: 1}, transport: %{type: "web"}},
               tenant_id: "t",
               actor_id: "a"
             )

    assert {:ok, plan} = FlowCompiler.compile(flow, invocation, %{host_tools: %{}})
    staff = plan.participants["staff"]
    incomplete = %{staff | capabilities: %{staff.capabilities | text_to_speech: nil}}
    plan = %{plan | participants: Map.put(plan.participants, "staff", incomplete)}

    assert {:error,
            %{details: %{"path" => ["participants", "staff", "capabilities", "text_to_speech"]}}} =
             Vxpipe.CallEngine.PlanStartup.validate(plan, [])
  end

  test "Live 3 requires the inherited language model at publication but allows a draft" do
    speech = %{
      provider: "fish_audio",
      model: "live-3",
      options: %{voice: "1c8ce946e6c847e6a3b32a88cce2a1e4"}
    }

    source =
      put_in(flow_source(), [:defaults], %{
        model_type: "speech_to_speech",
        capabilities: %{speech_to_speech: speech}
      })

    assert {:ok, flow} = Flow.new(source, resource_id: "flow", revision: 1)

    assert [%{code: :missing_model_selection, details: details}] =
             CapabilityRequirements.missing_models(flow)

    assert details["path"] == ["defaults", "capabilities", "llm"]
    assert details["consumer"] == "agent"

    assert [%{kind: :speech_to_speech}, %{kind: :llm}] =
             CapabilityRequirements.responses(flow.participants["agent"], flow)

    assert [%{kind: :speech_to_text, status: :optional}] =
             CapabilityRequirements.runtimes(flow.participants["caller"], flow)

    assert [%{kind: :speech_to_speech}] =
             CapabilityRequirements.voice_uses(
               nil,
               "speech_to_speech",
               nil,
               source.defaults.capabilities,
               "agent"
             )
  end

  defp flow_source do
    %{
      schema_version: Flow.schema_version(),
      incoming_call: %{caller: "caller", handled_by: "agent"},
      defaults: %{
        model_type: "llm",
        capabilities: %{
          speech_to_text: %{provider: "morse_code", model: "morse"},
          text_to_speech: %{provider: "morse_code", model: "morse"},
          llm: %{provider: "fixture", model: "test"},
          speech_to_speech: %{provider: "morse_code", model: "morse"}
        }
      },
      participants: %{
        "caller" => %{
          type: "human",
          connection: %{service: "web", mode: "receive", admission: "start_call"}
        },
        "agent" => %{type: "agent", prompt: "Help."}
      }
    }
  end

  test "caller STT is required for LLM agents at the call default path" do
    source =
      update_in(flow_source(), [:defaults, :capabilities], &Map.delete(&1, :speech_to_text))

    assert {:ok, flow} = Flow.new(source, resource_id: "flow", revision: 1)
    uses = CapabilityRequirements.consumers(flow)

    assert Enum.any?(
             uses,
             &match?(
               %{
                 owner: "caller",
                 purpose: :caller_recognition,
                 kind: :speech_to_text,
                 status: :required,
                 selection: nil,
                 path: ["defaults", "capabilities", "speech_to_text"]
               },
               &1
             )
           )

    assert [%{details: %{"path" => ["defaults", "capabilities", "speech_to_text"]}} = error] =
             CapabilityRequirements.missing_models(flow)

    assert error.details["consumer"] == "caller"
    assert error.details["purpose"] == "caller_recognition"

    assert {:ok, invocation} =
             CallInvocation.new(%{flow: %{id: "flow", revision: 1}, transport: %{type: "web"}},
               tenant_id: "tenant",
               actor_id: "actor"
             )

    assert {:error, %{details: %{"path" => ["defaults", "capabilities", "speech_to_text"]}}} =
             FlowCompiler.compile(flow, invocation, %{host_tools: %{}})
  end

  test "caller STT requirement follows effective STS turn control" do
    base =
      flow_source()
      |> put_in([:defaults, :model_type], "speech_to_speech")
      |> update_in([:defaults, :capabilities], &Map.delete(&1, :speech_to_text))

    for {turn_control, required?} <- [{"provider", false}, {"external", true}, {"hybrid", true}] do
      source =
        put_in(base, [:defaults, :capabilities, :speech_to_speech], %{
          provider: "morse_code",
          model: "morse",
          options: %{turn_control: turn_control}
        })

      assert {:ok, flow} = Flow.new(source, resource_id: "flow", revision: 1)

      missing = CapabilityRequirements.missing_models(flow)

      if required? do
        assert [%{details: %{"path" => ["defaults", "capabilities", "speech_to_text"]}}] =
                 missing,
               "expected caller STT requirement for #{turn_control}"

        assert hd(missing).details["purpose"] == "caller_recognition"
      else
        assert missing == [], "expected no caller STT requirement for #{turn_control}"
      end
    end
  end

  test "optional configured caller STT is compiled and staff override works without call STT" do
    provider_source =
      flow_source()
      |> put_in([:defaults, :model_type], "speech_to_speech")
      |> put_in([:defaults, :capabilities, :speech_to_speech], %{
        provider: "morse_code",
        model: "morse",
        options: %{turn_control: "provider"}
      })

    assert {:ok, flow} = Flow.new(provider_source, resource_id: "flow", revision: 1)
    assert CapabilityRequirements.missing_models(flow) == []

    assert {:ok, invocation} =
             CallInvocation.new(%{flow: %{id: "flow", revision: 1}, transport: %{type: "web"}},
               tenant_id: "tenant",
               actor_id: "actor"
             )

    assert {:ok, plan} = FlowCompiler.compile(flow, invocation, %{host_tools: %{}})
    assert plan.participants["caller"].capabilities.speech_to_text.provider == "morse_code"

    staff_source =
      provider_source
      |> update_in([:defaults, :capabilities], &Map.delete(&1, :speech_to_text))
      |> put_in([:participants, "staff"], %{
        type: "human",
        connection: %{service: "web", mode: "receive", admission: "transfer"},
        capabilities: %{speech_to_text: %{provider: "morse_code", model: "morse"}}
      })

    assert {:ok, staff_flow} = Flow.new(staff_source, resource_id: "flow", revision: 1)
    assert CapabilityRequirements.missing_models(staff_flow) == []

    assert {:ok, staff_plan} = FlowCompiler.compile(staff_flow, invocation, %{host_tools: %{}})
    assert is_nil(staff_plan.participants["caller"].capabilities.speech_to_text)
    assert staff_plan.participants["staff"].capabilities.speech_to_text.provider == "morse_code"
  end

  test "selected plans pin the entry caller once and retain the reasons across transfers" do
    source =
      flow_source()
      |> put_in([:defaults, :model_type], "speech_to_speech")
      |> put_in([:participants, "agent", :transfers], ["second", "third"])
      |> put_in([:participants, "second"], %{type: "agent", model_type: "llm", prompt: "Help."})
      |> put_in([:participants, "third"], %{type: "agent", model_type: "llm", prompt: "Help."})

    for {direction, input} <- [
          {:incoming, source},
          {:outgoing, outgoing(source)}
        ] do
      assert {:ok, flow} = Flow.new(input, resource_id: "flow", revision: 1)
      assert {:ok, legacy} = compile_for_policy(flow, [])
      assert is_nil(Map.get(legacy, :transcript_sources))
      assert {:ok, plan} = compile_for_policy(flow, transcript_policy: :selected)
      assert %{transcript_policy: :selected, transcript_sources: sources} = plan
      assert plan.direction == direction
      assert sources.caller == :human_stt
      assert sources.entry_caller == "caller"
      assert sources.outputs == %{"agent" => :sts}
      assert plan.participants["caller"].capabilities.speech_to_text.model == "morse"

      requirements = CapabilityRequirements.transcripts(flow)
      assert requirements.required_by == [{"second", :llm_tts}, {"third", :llm_tts}]
      assert requirements.caller == :human_stt

      missing = update_in(input, [:defaults, :capabilities], &Map.delete(&1, :speech_to_text))
      assert {:ok, draft} = Flow.new(missing, resource_id: "flow", revision: 1)
      requirements = CapabilityRequirements.transcripts(draft)
      assert requirements.caller == :missing

      refute Enum.any?(
               CapabilityRequirements.consumers(draft, requirements),
               &(&1.purpose == :native_caller_evidence)
             )

      assert [%{details: details}] = Flow.model_issues(draft, requirements)
      assert details["path"] == ["defaults", "capabilities", "speech_to_text"]

      assert details["required_by"] == [
               %{"agent" => "second", "reason" => "llm_tts"},
               %{"agent" => "third", "reason" => "llm_tts"}
             ]

      assert {:error, %{code: :missing_model_selection}} =
               compile_for_policy(draft, transcript_policy: :selected)
    end
  end

  test "a missing model stays unresolved without hiding known requirements or admitting native evidence" do
    source =
      flow_source()
      |> put_in([:defaults, :model_type], "speech_to_speech")
      |> update_in(
        [:defaults, :capabilities],
        &Map.drop(&1, [:speech_to_speech, :speech_to_text])
      )
      |> put_in([:participants, "unknown"], %{type: "agent", prompt: "Help."})

    assert {:ok, flow} = Flow.new(source, resource_id: "flow", revision: 1)

    assert %{caller: :unresolved, unresolved: ["agent", "unknown"]} =
             CapabilityRequirements.transcripts(flow)

    refute Enum.any?(
             CapabilityRequirements.consumers(flow),
             &(&1.purpose == :native_caller_evidence)
           )

    assert [
             %{
               details: %{
                 "path" => ["defaults", "capabilities", "speech_to_speech"],
                 "consumers" => ["agent", "unknown"]
               }
             }
           ] = Flow.model_issues(flow)

    mixed =
      put_in(source, [:participants, "ordinary"], %{
        type: "agent",
        model_type: "llm",
        prompt: "Help."
      })

    assert {:ok, flow} = Flow.new(mixed, resource_id: "flow", revision: 1)

    assert %{caller: :missing, required_by: [{"ordinary", :llm_tts}]} =
             CapabilityRequirements.transcripts(flow)

    assert length(Flow.model_issues(flow)) == 2
  end

  test "the exact private session can require caller recognition independently of control" do
    speech = %{
      provider: "google",
      model: "test-output-only",
      options: %{turn_control: "external"}
    }

    base =
      flow_source()
      |> put_in([:defaults, :model_type], "speech_to_speech")
      |> put_in([:defaults, :capabilities, :speech_to_speech], speech)
      |> update_in([:defaults, :capabilities], &Map.delete(&1, :speech_to_text))

    assert {:error, _} = Vxpipe.CallEngine.Speech.Offerings.resolve(:sts, "google", speech.model)
    assert {:ok, flow} = Flow.new(base, resource_id: "flow", revision: 1)

    assert %{required_by: [{"agent", :external}, {"agent", :input_stt}]} =
             CapabilityRequirements.transcripts(flow)

    assert [%{details: %{"purpose" => "caller_recognition"}} = issue] = Flow.model_issues(flow)
    assert Flow.stored_model_issue?(Vxpipe.CallEngine.Error.to_public(issue))

    autonomous = put_in(base, [:defaults, :capabilities, :speech_to_speech, :options], %{})
    assert {:ok, missing} = Flow.new(autonomous, resource_id: "flow", revision: 1)

    assert {:error, %{code: :missing_model_selection}} =
             compile_for_policy(missing, transcript_policy: :selected)

    selected =
      put_in(autonomous, [:defaults, :capabilities, :speech_to_text], %{
        provider: "morse_code",
        model: "morse"
      })

    assert {:ok, ready} = Flow.new(selected, resource_id: "flow", revision: 1)
    assert {:ok, plan} = compile_for_policy(ready, transcript_policy: :selected)
    assert plan.transcript_sources.caller == :human_stt
    assert plan.transcript_sources.outputs == %{"agent" => :sts}
  end

  test "only the selected policy can activate an agent without native transcripts" do
    for id <- ["test-input-only", "test-audio-only"] do
      input =
        flow_source()
        |> put_in([:defaults, :model_type], "speech_to_speech")
        |> put_in([:defaults, :capabilities, :speech_to_speech], %{provider: "google", model: id})
        |> put_in([:participants, "agent", :capabilities], %{
          speech_to_text: %{provider: "morse_code", model: "morse"}
        })

      assert {:ok, flow} = Flow.new(input, resource_id: "flow", revision: 1)

      assert %{outputs: %{"agent" => :agent_stt}} =
               requirements = CapabilityRequirements.transcripts(flow)

      assert requirements.required_by ==
               if(id == "test-audio-only", do: [{"agent", :input_stt}], else: [])

      assert [%{details: %{"reason" => reason}} = issue] = Flow.model_issues(flow, nil, :legacy)
      serialized = Vxpipe.CallEngine.Error.to_public(issue)
      assert Flow.stored_model_issue?(serialized)
      refute Flow.stored_model_issue?(%{serialized | "message" => "Other issue"})
      assert reason =~ "agent speech recognition"

      assert {:error,
              %{
                code: :unsupported_call_plan,
                details: %{"path" => ["participants", "agent", "capabilities", "speech_to_text"]}
              }} =
               compile_for_policy(flow, transcript_policy: :legacy)

      assert {:error, _} = compile_for_policy(flow, [])
      assert {:ok, plan} = compile_for_policy(flow, transcript_policy: :selected)
      assert plan.transcript_sources.outputs == %{"agent" => :agent_stt}
    end
  end

  test "the staff override remains independent and inactive agent recognition stays out of credentials" do
    source =
      flow_source()
      |> put_in([:defaults, :model_type], "speech_to_speech")
      |> put_in([:defaults, :capabilities, :speech_to_speech], %{
        provider: "morse",
        model: "morse-duplex"
      })
      |> put_in([:participants, "agent", :capabilities], %{
        speech_to_text: %{
          provider: "deepgram",
          model: "flux-general-en",
          credential_name: "unused",
          options: %{encoding: "opus", sample_rate: 48_000}
        }
      })
      |> put_in([:participants, "staff"], %{
        type: "human",
        connection: %{service: "web", mode: "receive", admission: "transfer"},
        capabilities: %{speech_to_text: %{provider: "morse_code", model: "morse", vad: true}}
      })

    for configured <- [true, false] do
      input =
        if configured,
          do: source,
          else: update_in(source, [:defaults, :capabilities], &Map.delete(&1, :speech_to_text))

      assert {:ok, flow} = Flow.new(input, resource_id: "flow", revision: 1)
      assert {:ok, plan} = compile_for_policy(flow, transcript_policy: :selected)
      assert plan.transcript_sources.caller == if(configured, do: :human_stt, else: :sts)
      assert plan.participants["staff"].capabilities.speech_to_text.vad
      assert is_nil(plan.participants["agent"].capabilities.speech_to_text)
      assert flow.participants["agent"].capabilities.speech_to_text.credential_name == "unused"
      assert CapabilityRequirements.credential_groups(flow) == []

      assert Enum.any?(
               CapabilityRequirements.consumers(flow),
               &(&1.purpose == :native_caller_evidence)
             ) == not configured
    end
  end

  test "selected plans preflight noninitial speech and reject forged transfer controls" do
    source =
      flow_source()
      |> put_in([:defaults, :model_type], "speech_to_speech")
      |> put_in([:participants, "agent", :transfers], ["next"])
      |> put_in([:participants, "next"], %{
        type: "agent",
        prompt: "Help.",
        capabilities: %{speech_to_speech: %{provider: "morse_code", model: "morse-duplex"}}
      })

    assert {:ok, flow} = Flow.new(source, resource_id: "flow", revision: 1)
    assert {:ok, plan} = compile_for_policy(flow, transcript_policy: :selected)
    assert :ok = Vxpipe.CallEngine.PlanStartup.validate(plan, [])

    for mode <- ["external", "hybrid"] do
      target = plan.participants["agent"].capabilities.speech_to_speech
      control = %{target | options: %{"turn_control" => mode}}
      initial = put_in(plan.participants["agent"].capabilities.speech_to_speech, control)
      assert :ok = Vxpipe.CallEngine.PlanStartup.validate(initial, [])
      redirected = put_in(plan.participants["next"].capabilities.speech_to_speech, control)
      assert {:error, _} = Vxpipe.CallEngine.PlanStartup.validate(redirected, [])
      assert {:error, _} = Vxpipe.CallEngine.PlanStartup.new(redirected, [])
      unreachable = put_in(redirected.participants["agent"].transfers, [])
      assert :ok = Vxpipe.CallEngine.PlanStartup.validate(unreachable, [])
    end

    bad_runtime = [
      speech_to_speech: [
        providers: %{Vxpipe.Providers.MorseCode.DuplexSTSSession => [unknown: true]}
      ]
    ]

    assert {:error, _} = Vxpipe.CallEngine.PlanStartup.validate(plan, bad_runtime)
    assert {:error, _} = Vxpipe.CallEngine.PlanStartup.new(plan, bad_runtime)
  end

  test "draft-only validation never turns a missing caller into a runnable selected plan" do
    source =
      update_in(flow_source(), [:defaults, :capabilities], &Map.delete(&1, :speech_to_text))

    assert {:ok, flow} = Flow.new(source, resource_id: "flow", revision: 1)
    assert {:ok, _draft} = compile_for_policy(flow, draft_validation: true)

    assert {:error, %{code: :missing_model_selection}} =
             compile_for_policy(flow, draft_validation: true, transcript_policy: :selected)
  end

  defp outgoing(source) do
    source
    |> Map.delete(:incoming_call)
    |> Map.put(:outgoing_call, %{callee: "caller", handled_by: "agent"})
    |> put_in([:participants, "caller", :connection], %{
      service: "phone",
      mode: "dial",
      number: "+15550001000"
    })
  end

  defp compile_for_policy(flow, options) do
    assert {:ok, invocation} =
             CallInvocation.new(%{flow: %{id: "flow", revision: 1}, transport: %{type: "web"}},
               tenant_id: "tenant",
               actor_id: "actor"
             )

    FlowCompiler.compile(flow, invocation, %{host_tools: %{}}, options)
  end
end
