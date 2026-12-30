defmodule Vxpipe.CallEngine.TestFishLiveRoom do
  @moduledoc "The same compiled Live 3 plan and controlled LLM for the wire fixture and hosted check."
  import ExUnit.Assertions
  import ExUnit.Callbacks
  alias Vxpipe.AgentRuntime.ModelResponse
  alias Vxpipe.CallEngine
  alias Vxpipe.CallEngine.{CallInvocation, Flow, FlowCompiler}

  def install_model do
    original = Application.fetch_env!(:vxpipe_call_engine, CallEngine.Application)

    runtime =
      Keyword.update!(
        original,
        :agent_runtime,
        &Keyword.put(&1, :fixture, {CallEngine.TestAgentRuntimeModelProvider, [owner: self()]})
      )

    Application.put_env(:vxpipe_call_engine, CallEngine.Application, runtime)
    on_exit(fn -> Application.put_env(:vxpipe_call_engine, CallEngine.Application, original) end)
    :ok
  end

  def answer(model, text, options \\ []) do
    json =
      JSON.encode!(%{
        "type" => "participant_message",
        "participant_id" => "assistant",
        "agent_mode" => "speaker",
        "message" => text
      })

    {:ok, response} = ModelResponse.new([text: json, tool_calls: []] ++ options)
    send(model, {:test_agent_runtime_response, {:ok, response}})
  end

  def plan(opening, caller_options, fixture, opts) do
    source = %{
      schema_version: Flow.schema_version(),
      wait_sounds: %{call_setup: nil},
      incoming_call: %{caller: "caller", handled_by: "assistant"},
      defaults: %{
        model_type: "speech_to_speech",
        capabilities: %{
          llm: %{provider: "fixture", model: "echo"},
          speech_to_speech: %{provider: "fish_audio", model: "live-3"}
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
          first_message: opening,
          tools: %{},
          transfers: []
        }
      }
    }

    source = Map.put(source, :media_policy, Keyword.get(opts, :media_policy, %{}))
    source = update_in(source, [:defaults, :capabilities], &Map.merge(&1, caller_options))

    source =
      case fixture do
        :tool ->
          put_in(source, [:participants, "assistant", :tools], %{
            "submitted_host_tool" => %{
              type: "host",
              tool: "submitted_host_tool",
              conversation_mode: "blocking"
            }
          })

        :data ->
          source
          |> Map.put(:call_variables, %{sections: CallEngine.TestDataRequestVoice.sections()})
          |> put_in([:participants, "assistant", :variable_permissions], %{"crm" => ["read"]})
          |> put_in(
            [:participants, "assistant", :tools],
            CallEngine.TestDataRequestVoice.tools(%{})
          )

        other when other in [:plain, :archive] ->
          source
      end

    assert {:ok, flow} = Flow.new(source, resource_id: "speech-llm", revision: 1)

    assert {:ok, invocation} =
             CallInvocation.new(
               %{flow: %{id: "speech-llm", revision: 1}, transport: %{type: "web"}},
               tenant_id: "tenant-llm",
               actor_id: "operator"
             )

    assert {:ok, plan} =
             FlowCompiler.compile(
               flow,
               invocation,
               %{
                 host_tools: %{"submitted_host_tool" => CallEngine.TestSubmittedHostTool}
               },
               Keyword.take(opts, [:transcript_policy])
             )

    if fixture == :data, do: CallEngine.TestDataRequestVoice.pin(plan, flow), else: plan
  end
end
