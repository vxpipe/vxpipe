defmodule Vxpipe.Persistence.AgentTranscriptCodecTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.{CallInvocation, Flow, FlowCompiler}
  alias Vxpipe.Persistence.ResolvedPlanCodec

  test "a stored agent output choice requires its own pinned credential and survives replay" do
    plan = plan()
    wire = ResolvedPlanCodec.encode(plan)
    assert {:ok, replay} = ResolvedPlanCodec.decode(wire)
    assert replay == plan
    assert ResolvedPlanCodec.encode(replay) == wire
    assert plan.transcript_policy == :selected
    assert plan.transcript_sources.outputs == %{"agent" => :agent_stt}
    assert plan.participants["agent"].capabilities.speech_to_text.credential_name == "played"
    assert plan.participants["caller"].capabilities.speech_to_text.provider == "morse_code"

    for changed <- [
          %{
            plan
            | credential_bindings: Map.delete(plan.credential_bindings, {"google", "played"})
          },
          put_in(plan.credential_bindings[{"google", "played"}]["tenant_key"], "another"),
          put_in(plan.participants["agent"].capabilities.speech_to_text, nil),
          put_in(plan.transcript_sources.outputs["agent"], :sts),
          put_in(plan.participants["agent"].capabilities.speech_to_text.vad, true),
          %{plan | transcript_policy: nil, transcript_sources: nil},
          put_in(
            %{plan | transcript_policy: nil, transcript_sources: nil}.participants["agent"].capabilities.speech_to_text,
            nil
          )
        ] do
      assert {:error, :invalid_stored_call_plan} =
               ResolvedPlanCodec.decode(ResolvedPlanCodec.encode(changed))
    end
  end

  test "disabled recognition survives replay only with an explicit pin and no agent recognizer" do
    enabled = plan()
    disabled = put_in(enabled.participants["agent"].capabilities.speech_to_text, nil)
    disabled = put_in(disabled.transcript_sources.outputs["agent"], :none)

    disabled = %{
      disabled
      | credential_bindings: Map.delete(disabled.credential_bindings, {"google", "played"})
    }

    assert {:ok, ^disabled} = ResolvedPlanCodec.decode(ResolvedPlanCodec.encode(disabled))

    for invalid <- [
          put_in(enabled.transcript_sources.outputs["agent"], :none),
          put_in(disabled.transcript_sources.outputs, %{})
        ] do
      assert {:error, :invalid_stored_call_plan} =
               ResolvedPlanCodec.decode(ResolvedPlanCodec.encode(invalid))
    end
  end

  defp plan do
    source = %{
      schema_version: Flow.schema_version(),
      incoming_call: %{caller: "caller", handled_by: "agent"},
      defaults: %{
        model_type: "speech_to_speech",
        capabilities: %{
          speech_to_text: %{provider: "morse_code", model: "morse"},
          speech_to_speech: %{provider: "google", model: "test-audio-only"}
        }
      },
      participants: %{
        "caller" => %{
          type: "human",
          connection: %{service: "web", mode: "receive", admission: "start_call"}
        },
        "agent" => %{
          type: "agent",
          prompt: "Help.",
          capabilities: %{
            speech_to_text: %{
              provider: "google",
              model: "test-buffered",
              languages: ["en"],
              credential_name: "played"
            }
          }
        }
      }
    }

    assert {:ok, flow} = Flow.new(source, resource_id: "flow", revision: 1)

    assert {:ok, invocation} =
             CallInvocation.new(%{flow: %{id: "flow", revision: 1}, transport: %{type: "web"}},
               tenant_id: "tenant",
               actor_id: "actor"
             )

    assert {:ok, plan} =
             FlowCompiler.compile(flow, invocation, %{host_tools: %{}},
               transcript_policy: :selected
             )

    bindings =
      for name <- ["default", "played"], into: %{} do
        {{"google", name}, %{"scope" => "tenant", "id" => name, "tenant_key" => "tenant"}}
      end

    %{plan | credential_bindings: bindings}
  end
end
