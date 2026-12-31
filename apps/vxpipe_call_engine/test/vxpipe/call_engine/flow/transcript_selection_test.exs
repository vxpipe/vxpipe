defmodule Vxpipe.CallEngine.Flow.TranscriptSelectionTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine
  alias Vxpipe.CallEngine.{CallInvocation, Flow, PlanStartup}
  alias Vxpipe.CallEngine.Flow.CapabilityRequirements
  alias Vxpipe.CallEngine.ResolvedCallPlan.TranscriptSources
  alias Vxpipe.CallEngine.TestTenantCredentialSource

  @stt %{provider: "morse_code", model: "morse"}
  @caller_path ["defaults", "capabilities", "speech_to_text"]
  @agent_path ["participants", "agent", "capabilities", "speech_to_text"]

  for {model, needs_caller?, needs_agent?} <- [
        {"gemini-live-1", false, false},
        {"test-output-only", true, false},
        {"test-input-only", false, true},
        {"test-audio-only", true, true},
        {"test-assisted", false, false},
        {"test-assisted-input", false, true},
        {"test-assisted-output", true, false},
        {"test-assisted-audio", true, true}
      ],
      caller? <- [false, true],
      agent? <- [false, true] do
    test "#{model} with caller STT #{caller?} and agent STT #{agent?}" do
      input = source(unquote(model), unquote(caller?), unquote(agent?))
      assert {:ok, flow} = Flow.new(input, resource_id: "flow", revision: 1)
      assert {:ok, ^flow} = Flow.from_json(JSON.encode!(input), resource_id: "flow", revision: 1)

      expected =
        for {missing?, path} <- [
              {unquote(needs_caller? and not caller?), @caller_path}
            ],
            missing?,
            do: path

      if expected == [] do
        caller = if unquote(caller?), do: :human_stt, else: :sts

        agent =
          unquote(
            cond do
              not needs_agent? -> :sts
              agent? -> :agent_stt
              true -> :none
            end
          )

        check_activation(flow, caller, agent)
      else
        issues = Flow.model_issues(flow)
        assert Enum.sort(Enum.map(issues, & &1.details["path"])) == Enum.sort(expected)
        assert Enum.all?(issues, &(&1.code == :missing_model_selection))
        assert Enum.all?(issues, &Flow.stored_model_issue?(CallEngine.Error.to_public(&1)))
        assert {:error, %{code: :missing_model_selection}} = compile(flow)
      end
    end
  end

  test "active agent speech-to-text rejects caller voice activity settings" do
    for value <- [false, true] do
      input =
        put_in(
          source("test-input-only", false, true),
          [:participants, "agent", :capabilities, :speech_to_text, :vad],
          value
        )

      assert {:error, error} = Flow.new(input, resource_id: "flow", revision: 1)
      assert error.details["path"] == @agent_path ++ ["vad"]

      dormant =
        put_in(input, [:defaults, :capabilities, :speech_to_speech, :model], "gemini-live-1")

      assert {:ok, flow} = Flow.new(dormant, resource_id: "flow", revision: 1)
      assert flow.participants["agent"].capabilities.speech_to_text.vad == value
      check_activation(flow, :sts, :sts)
    end
  end

  defp check_activation(flow, caller, agent) do
    assert Flow.model_issues(flow) == []
    assert {:ok, plan} = compile(flow)
    assert %{caller: ^caller, outputs: %{"agent" => ^agent}} = sources = plan.transcript_sources
    assert TranscriptSources.valid?(plan)
    assert {:ok, ^sources, equivalent?} = CapabilityRequirements.transcript_choices(flow)
    if agent != :sts, do: refute(equivalent?)

    credentials = %{{"tenant", "google", "default"} => %{"api_key" => "guest-key"}}

    runtime =
      Application.fetch_env!(:vxpipe_call_engine, CallEngine.Application)
      |> Keyword.fetch!(:agent_runtime)
      |> Keyword.put(:fixture, {CallEngine.TestAgentRuntimeModelProvider, [owner: self()]})

    options = [
      owner: self(),
      agent_runtime: runtime,
      credential_source: {TestTenantCredentialSource, {self(), credentials}}
    ]

    assert {:ok, startup} = PlanStartup.new(plan, options)

    assert Map.get(startup.speech_to_text_runtimes, plan.participants["caller"].participant_id) !=
             nil == (caller == :human_stt)

    refute Map.get(startup.speech_to_text_runtimes, plan.participants["agent"].participant_id)
    assert startup.speech_to_speech.agent_transcription != nil == (agent == :agent_stt)
  end

  defp compile(flow) do
    assert {:ok, invocation} =
             CallInvocation.new(%{flow: %{id: "flow", revision: 1}, transport: %{type: "web"}},
               tenant_id: "tenant",
               actor_id: "actor"
             )

    CallEngine.compile_flow(flow, invocation, %{host_tools: %{}})
  end

  defp source(model, caller?, agent?) do
    defaults = %{speech_to_speech: %{provider: "google", model: model}}

    defaults =
      if String.starts_with?(model, "test-assisted"),
        do: Map.put(defaults, :llm, %{provider: "fixture", model: "echo"}),
        else: defaults

    %{
      schema_version: Flow.schema_version(),
      incoming_call: %{caller: "caller", handled_by: "agent"},
      defaults: %{
        model_type: "speech_to_speech",
        capabilities: if(caller?, do: Map.put(defaults, :speech_to_text, @stt), else: defaults)
      },
      participants: %{
        "caller" => %{
          type: "human",
          connection: %{service: "web", mode: "receive", admission: "start_call"}
        },
        "agent" => %{
          type: "agent",
          prompt: "Help.",
          capabilities: if(agent?, do: %{speech_to_text: @stt}, else: %{})
        }
      }
    }
  end
end
