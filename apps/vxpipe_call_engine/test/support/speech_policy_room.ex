defmodule Vxpipe.CallEngine.TestSpeechPolicyRoom do
  @moduledoc false
  import ExUnit.Assertions
  alias Vxpipe.CallEngine.{CallInvocation, Flow, FlowCompiler}
  alias Vxpipe.CallEngine.Command.AttachConnection

  def compile_plan(options \\ []) do
    media_policy =
      Keyword.get(options, :media_policy, %{transcript_routes: %{}, save_transcripts: false})

    caller_stt = %{
      provider: "deepgram",
      model: "flux-general-multi",
      options: %{encoding: "opus", sample_rate: 48_000}
    }

    participants = %{"caller" => human_participant(), "receiver" => human_participant()}

    participants =
      if Keyword.get(options, :observer?, false),
        do: Map.put(participants, "observer", human_participant()),
        else: participants

    participants =
      if Keyword.get(options, :restrictor?, false) do
        Map.put(
          participants,
          "restrictor",
          Map.put(
            human_participant(),
            :while_present,
            Keyword.get(options, :restriction, %{
              transcript_routes: %{},
              save_transcripts: false
            })
          )
        )
      else
        participants
      end

    input = %{
      schema_version: Flow.schema_version(),
      incoming_call: %{caller: "caller", handled_by: "receiver"},
      defaults: %{model_type: "llm", capabilities: %{speech_to_text: caller_stt}},
      media_policy: media_policy,
      call_variables: %{sections: %{}},
      participants: participants,
      limits: %{max_duration_ms: 60_000}
    }

    assert {:ok, flow} =
             Flow.new(input, resource_id: "stt-policy-room", revision: 1)

    assert {:ok, invocation} =
             CallInvocation.new(
               %{
                 flow: %{id: "stt-policy-room", revision: 1},
                 initial_variables: %{},
                 transport: %{type: "web"}
               },
               tenant_id: "tenant-stt-policy",
               actor_id: "actor-stt-policy",
               call_id: unique_id("call-stt-policy"),
               room_id: unique_id("room-stt-policy")
             )

    registries = %{
      host_tools: %{}
    }

    assert {:ok, plan} = FlowCompiler.compile(flow, invocation, registries)

    # These policy transitions exercise one live recognizer. Other speakers are
    # optional in a prepared plan and the private-allocation cases add their own.
    participants =
      Map.new(plan.participants, fn
        {key, %{kind: :human} = human} when key != plan.entry_caller ->
          {key, %{human | capabilities: %{human.capabilities | speech_to_text: nil}}}

        binding ->
          binding
      end)

    %{plan | participants: participants}
  end

  defp human_participant() do
    %{
      type: "human",
      connection: %{service: "web", mode: "receive", admission: "start_call"}
    }
  end

  def attach(plan, room, participant, connection_id) do
    assert {:ok, command} =
             AttachConnection.new(
               tenant_id: plan.tenant_id,
               actor_id: plan.actor_id,
               room_id: plan.room_id,
               incarnation_id: room.incarnation_id,
               participant_id: participant.participant_id,
               connection_id: connection_id,
               deadline: DateTime.add(DateTime.utc_now(), 5, :second)
             )

    assert {:ok, attachment} =
             Vxpipe.CallEngine.TestTransferConnection.attach(command, nil,
               input_track: %{
                 track_id: "track-stt-policy",
                 codec: :opus,
                 sample_rate: 48_000,
                 channels: 1
               }
             )

    attachment
  end

  def unique_id(prefix) do
    "#{prefix}-#{System.unique_integer([:positive, :monotonic])}"
  end
end
