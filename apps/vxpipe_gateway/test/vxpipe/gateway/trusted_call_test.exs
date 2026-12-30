defmodule Vxpipe.Gateway.TrustedCallTest do
  use ExUnit.Case, async: true

  alias Vxpipe.Gateway.TrustedCall

  test "trusted rooms share current transcript selection while preserving tool visibility" do
    assert {:error, :invalid_config} =
             TrustedCall.new(Keyword.put(options(), :transcript_policy, :legacy))

    assert {:ok, trusted} = TrustedCall.new(Keyword.put(options(), :tool_visibility, "full"))

    assert {:ok, plan} =
             TrustedCall.compile(
               trusted,
               [tenant_id: "tenant", actor_id: "actor"],
               "trusted-room"
             )

    assert plan.transcript_policy == :selected
    assert plan.transcript_sources.caller == :human_stt
    assert plan.transcript_sources.entry_caller == "caller"
    assert plan.room_id == "trusted-room"
    assert plan.tool_visibility.default == :full
  end

  test "trusted input uses inline selections with only the host-tool registry" do
    assert {:ok, trusted} = TrustedCall.new(options())
    assert trusted.registries == %{host_tools: %{}}
    assert trusted.flow.default_capabilities.llm.provider == "fixture"
  end

  test "the retired capability-profile configuration is rejected" do
    assert {:error, :invalid_config} =
             TrustedCall.new(Keyword.put(options(), :capability_profiles, %{}))
  end

  defp options do
    [
      resource_id: "trusted-inline",
      revision: 1,
      host_tools: %{},
      flow: %{
        schema_version: Vxpipe.CallEngine.Flow.schema_version(),
        incoming_call: %{caller: "caller", handled_by: "assistant"},
        wait_sounds: nil,
        defaults: %{
          model_type: "llm",
          capabilities: %{
            speech_to_text: %{provider: "morse_code", model: "morse"},
            llm: %{provider: "fixture", model: "local"},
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
            prompt: "Answer briefly.",
            first_message: %{mode: "wait_for_input"},
            tools: %{},
            transfers: []
          }
        }
      }
    ]
  end
end
