defmodule Vxpipe.CallEngine.Flow.STSSelectionTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.{Flow, CallInvocation, FlowCompiler}

  test "the removed output recognizer is rejected in an agent or call default" do
    speech = %{provider: "morse_code", model: "morse"}
    agent = %{speech_to_speech: speech}

    assert {:error, error} =
             compile_with_agent_caps(Map.put(agent, :output_speech_to_text, speech))

    assert error.code == :invalid_flow

    assert error.details["path"] == [
             "participants",
             "assistant",
             "capabilities",
             "output_speech_to_text"
           ]

    assert {:error, error} = compile_with_agent_caps(agent, %{output_speech_to_text: speech})
    assert error.code == :invalid_flow
    assert error.details["path"] == ["defaults", "capabilities", "output_speech_to_text"]
  end

  test "inactive response selections stay out of the selected runtime" do
    speech = %{provider: "morse_code", model: "morse"}
    llm = %{provider: "fixture", model: "echo"}

    assert {:ok, native} =
             compile_with_agent_caps(%{
               llm: llm,
               text_to_speech: speech,
               speech_to_speech: speech
             })

    native_caps = native.participants["assistant"].capabilities
    assert native_caps.speech_to_speech.provider == "morse_code"
    assert is_nil(native_caps.llm) and is_nil(native_caps.text_to_speech)
  end

  test "turn-control selection is independent of transcript sources" do
    for turn_control <- ["provider", "external", "hybrid"] do
      assert {:ok, plan} =
               compile_with_agent_caps(
                 %{
                   speech_to_speech: %{
                     provider: "morse_code",
                     model: "morse",
                     options: %{turn_control: turn_control}
                   }
                 },
                 %{speech_to_text: %{provider: "morse_code", model: "morse", options: %{}}}
               )

      caps = plan.participants["assistant"].capabilities
      assert caps.speech_to_speech.provider == "morse_code"
      assert caps.speech_to_speech.options == %{"turn_control" => turn_control}
    end

    assert {:error, _} =
             compile_with_agent_caps(%{
               speech_to_speech: %{
                 provider: "morse_code",
                 model: "morse",
                 options: %{turn_control: "automatic"}
               }
             })
  end

  test "caller STT may coexist with agent STS" do
    assert {:ok, plan} =
             compile_with_agent_caps(
               %{speech_to_speech: %{provider: "morse_code", model: "morse", options: %{}}},
               %{speech_to_text: %{provider: "morse_code", model: "morse", options: %{}}}
             )

    assert plan.participants["caller"].capabilities.speech_to_text.provider == "morse_code"
    assert plan.participants["assistant"].capabilities.speech_to_speech.provider == "morse_code"
  end

  test "existing text-model selection still compiles unchanged" do
    assert {:ok, plan} =
             compile_with_agent_caps(
               %{
                 llm: %{provider: "fixture", model: "echo", options: %{}},
                 text_to_speech: %{provider: "morse_code", model: "morse"}
               },
               %{speech_to_text: %{provider: "morse_code", model: "morse"}}
             )

    caps = plan.participants["assistant"].capabilities
    assert caps.llm.provider == "fixture"
    assert caps.speech_to_speech == nil
  end

  test "an author cannot set the policy or model transcript flags" do
    speech = %{provider: "morse_code", model: "morse"}

    for key <- [
          :requires_input_stt,
          :requires_output_stt,
          :requires_llm,
          :transcript_policy,
          :transcript_sources
        ] do
      assert {:error, %{code: :invalid_flow}} =
               compile_with_agent_caps(%{speech_to_speech: Map.put(speech, key, true)})
    end

    for key <- [:transcript_sources, :transcript_policy] do
      assert {:error, %{code: :invalid_flow, details: %{"path" => [path]}}} =
               Flow.new(%{key => "legacy", schema_version: Flow.schema_version()},
                 resource_id: "sts",
                 revision: 1
               )

      assert path == Atom.to_string(key)
    end

    assert {:error, %{code: :flow_resolution_failed}} =
             compile_with_agent_caps(%{speech_to_speech: speech}, %{},
               transcript_policy: :unknown
             )
  end

  test "selected plans use the active session only without a caller selection, including Live 3" do
    speech = %{
      provider: "fish_audio",
      model: "live-3",
      options: %{voice: "1c8ce946e6c847e6a3b32a88cce2a1e4"}
    }

    caps = %{speech_to_speech: speech, llm: %{provider: "fixture", model: "echo"}}

    for {defaults, expected} <- [
          {%{}, :sts},
          {%{speech_to_text: %{provider: "morse", model: "morse"}}, :human_stt}
        ] do
      assert {:ok, plan} = compile_with_agent_caps(caps, defaults, transcript_policy: :selected)
      assert plan.transcript_sources.caller == expected
      assert plan.transcript_sources.outputs == %{"assistant" => :sts}
      assert plan.participants["assistant"].capabilities.llm.model == "echo"
      assert {:ok, legacy} = compile_with_agent_caps(caps, defaults)
      assert legacy.transcript_policy == nil
      assert legacy.transcript_sources == nil
    end
  end

  test "selection-only speech models resolve their own reply requirement" do
    speech = %{
      provider: "google",
      model: "test-assisted",
      options: %{voice: "1c8ce946e6c847e6a3b32a88cce2a1e4"}
    }

    assert {:error, _} = Vxpipe.CallEngine.Speech.Offerings.resolve(:sts, "google", speech.model)

    assert {:error,
            %{
              code: :missing_model_selection,
              details: %{"path" => ["defaults", "capabilities", "llm"]}
            }} =
             compile_with_agent_caps(%{speech_to_speech: speech}, %{},
               transcript_policy: :selected
             )

    assert {:ok, plan} =
             compile_with_agent_caps(
               %{speech_to_speech: speech},
               %{llm: %{provider: "fixture", model: "echo"}},
               transcript_policy: :selected
             )

    assert plan.participants["assistant"].capabilities.llm.model == "echo"
    assert plan.transcript_sources.caller == :sts
  end

  defp compile_with_agent_caps(agent_caps, caller_caps \\ %{}, options \\ []) do
    model_type =
      if Map.has_key?(agent_caps, :speech_to_speech), do: "speech_to_speech", else: "llm"

    source = %{
      schema_version: Flow.schema_version(),
      name: "STS selection",
      incoming_call: %{caller: "caller", handled_by: "assistant"},
      defaults: %{model_type: model_type, capabilities: caller_caps},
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
           ) do
      FlowCompiler.compile(flow, invocation, %{host_tools: %{}}, options)
    end
  end
end
