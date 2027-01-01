defmodule Vxpipe.CallEngine.TestScribeRoom do
  @moduledoc false
  import ExUnit.Assertions
  alias Vxpipe.CallEngine
  alias Vxpipe.CallEngine.{CallInvocation, Flow, FlowCompiler, TestTransferConnection}
  alias Vxpipe.CallEngine.Command.AttachConnection
  alias Vxpipe.CallEngine.Media.AudioFrame

  def plan(receiver_options \\ %{}) do
    human = %{
      type: "human",
      connection: %{service: "web", mode: "receive", admission: "start_call"}
    }

    assert {:ok, spec} =
             Flow.new(
               %{
                 schema_version: Flow.schema_version(),
                 incoming_call: %{caller: "caller", handled_by: "receiver"},
                 defaults: %{
                   model_type: "llm",
                   capabilities: %{
                     speech_to_text: %{provider: "elevenlabs", model: "scribe_v2_realtime"}
                   }
                 },
                 media_policy: %{save_transcripts: true},
                 call_variables: %{sections: %{}},
                 participants: %{
                   "caller" => human,
                   "receiver" => Map.merge(human, receiver_options)
                 },
                 limits: %{max_duration_ms: 60_000}
               },
               resource_id: "scribe-room-spec",
               revision: 1
             )

    assert {:ok, invocation} =
             CallInvocation.new(
               %{flow: %{id: "scribe-room-spec", revision: 1}, transport: %{type: "web"}},
               tenant_id: "scribe-room-tenant",
               actor_id: "scribe-room-actor"
             )

    assert {:ok, plan} = FlowCompiler.compile(spec, invocation, %{host_tools: %{}})
    plan
  end

  def command(plan, room, participant_id) do
    participant = Map.fetch!(plan.participants, participant_id)

    assert {:ok, command} =
             AttachConnection.new(
               tenant_id: plan.tenant_id,
               actor_id: plan.actor_id,
               room_id: plan.room_id,
               incarnation_id: room.incarnation_id,
               participant_id: participant.participant_id,
               connection_id: "scribe-room-#{participant_id}",
               deadline: DateTime.add(DateTime.utc_now(), 5, :second)
             )

    command
  end

  def attach(plan, room, participant_id) do
    command = command(plan, room, participant_id)

    assert {:ok, attachment} =
             TestTransferConnection.attach(command, nil,
               input_track: %{
                 track_id: "scribe-room-track",
                 codec: :linear16,
                 sample_rate: 16_000,
                 channels: 1
               }
             )

    attachment
  end

  def push(plan, room, attachment, sequence, audio) do
    participant = Map.fetch!(plan.participants, plan.entry_caller)

    assert :ok =
             CallEngine.push_audio(attachment, %AudioFrame{
               tenant_id: plan.tenant_id,
               room_id: plan.room_id,
               incarnation_id: room.incarnation_id,
               participant_id: participant.participant_id,
               connection_id: "scribe-room-#{plan.entry_caller}",
               track_id: "scribe-room-track",
               codec: :linear16,
               sample_rate: 16_000,
               channels: 1,
               sequence_number: sequence,
               timestamp: (sequence - 1) * div(byte_size(audio), 2),
               payload: audio,
               received_at: System.monotonic_time(:millisecond)
             })
  end
end
