defmodule Vxpipe.Providers.ElevenLabs.STTRoomTest do
  use ExUnit.Case, async: false

  alias Vxpipe.CallEngine
  alias Vxpipe.CallEngine.{CallInvocation, Flow, FlowCompiler, TestCallStartup}
  alias Vxpipe.CallEngine.{TestTenantCredentialSource, TestTransferConnection}
  alias Vxpipe.CallEngine.Command.AttachConnection
  alias Vxpipe.CallEngine.Event.ParticipantTranscription
  alias Vxpipe.CallEngine.Media.{AudioFrame, Ingress}
  alias Vxpipe.CallEngine.Readiness.Collector
  alias Vxpipe.CallEngine.TestElevenLabsScribeTransport, as: Wire
  alias Vxpipe.Providers.ElevenLabs.STTSession

  setup do
    original = Application.fetch_env!(:vxpipe_call_engine, Vxpipe.CallEngine.Application)

    settings = [
      enabled: true,
      wire_module: Wire,
      wire_options: [observer: self()],
      media_ingress: [
        maximum_frames: 50,
        maximum_bytes: 262_144,
        maximum_age_ms: 2_000,
        maximum_consecutive_overflows: 5
      ]
    ]

    Application.put_env(
      :vxpipe_call_engine,
      Vxpipe.CallEngine.Application,
      Keyword.put(original, :speech_to_text, providers: %{STTSession => settings})
    )

    on_exit(fn ->
      Application.put_env(:vxpipe_call_engine, Vxpipe.CallEngine.Application, original)
    end)
  end

  test "default Scribe groups committed segments until provider silence and accepts the next turn" do
    plan = plan()
    bindings = %{{plan.tenant_id, "elevenlabs", "default"} => %{"api_key" => "synthetic-key"}}

    assert {:ok, room} =
             TestCallStartup.start_call(plan,
               credential_source: {TestTenantCredentialSource, {self(), bindings}}
             )

    [{authority, _}] =
      Registry.lookup(Vxpipe.CallEngine.RoomRegistry, {plan.tenant_id, plan.room_id})

    on_exit(fn ->
      try do
        GenServer.stop(authority, :shutdown)
      catch
        :exit, {:noproc, _call} -> :ok
      end
    end)

    caller = attach(plan, room, plan.entry_caller)
    assert_receive {:scribe_started, wire}, 1_000
    _receiver = attach(plan, room, plan.entry_receiver)
    assert_receive {:scribe_started, receiver_wire}, 1_000
    assert :ok = Wire.deliver(receiver_wire, {:ready, "synthetic-receiver"})
    assert {:ok, resources} = Ingress.readiness_resources(caller.media_ingress)
    speech = Enum.find(resources, &(&1.kind == :speech_to_text))

    collector =
      start_supervised!(
        {Collector,
         owner: self(),
         incarnation_id: room.incarnation_id,
         attempt_id: "scribe-room",
         resources: [speech],
         deadline_ms: System.monotonic_time(:millisecond) + 5_000}
      )

    assert :ok = Wire.deliver(wire, {:ready, "synthetic-first"})
    assert_receive {:vxpipe_readiness_changed, ^collector, %{status: :ready}}, 1_000
    TestCallStartup.await_ready(plan.room_id)

    audio = :binary.copy(<<1, 0>>, 2_048)
    push(plan, room, caller, 1, audio)
    assert_receive {:scribe_audio, ^wire, _audio}, 1_000
    assert :ok = Wire.deliver(wire, {:segment, "First segment."})

    assert_receive {:vxpipe_event,
                    %ParticipantTranscription{
                      text: "First segment.",
                      final: false,
                      provider_turn_index: 0
                    }},
                   1_000

    assert :ok = Wire.deliver(wire, {:segment, "The same caller turn."})
    assert :ok = Wire.deliver(wire, {:partial, ""})

    assert_receive {:vxpipe_event,
                    %ParticipantTranscription{
                      text: "First segment. The same caller turn.",
                      final: true,
                      provider_turn_index: 0
                    }},
                   1_000

    push(plan, room, caller, 2, audio)
    assert_receive {:scribe_audio, ^wire, _audio}, 1_000
    refute_received {:scribe_started, _replacement}
    assert :ok = Wire.deliver(wire, {:segment, "Yes."})
    assert :ok = Wire.deliver(wire, {:partial, ""})

    assert_receive {:vxpipe_event,
                    %ParticipantTranscription{
                      text: "Yes.",
                      final: true,
                      provider_turn_index: 1
                    }},
                   1_000

    refute_received {:scribe_commit, ^wire}
  end

  defp plan do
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
                 participants: %{"caller" => human, "receiver" => human},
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

  defp attach(plan, room, participant_id) do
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

  defp push(plan, room, attachment, sequence, audio) do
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
               timestamp: sequence * 16_000,
               payload: audio,
               received_at: System.monotonic_time(:millisecond)
             })
  end
end
