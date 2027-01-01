defmodule Vxpipe.Providers.ElevenLabs.STTRoomTest do
  use ExUnit.Case, async: false

  import Vxpipe.CallEngine.TestScribeRoom
  alias Vxpipe.CallEngine.TestCallStartup
  alias Vxpipe.CallEngine.{TestTenantCredentialSource, TestTransferConnection}
  alias Vxpipe.CallEngine.Event.ParticipantTranscription
  alias Vxpipe.CallEngine.Media.Ingress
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

  test "one remote microphone is reserved through startup and released on detach" do
    plan = plan()
    bindings = %{{plan.tenant_id, "elevenlabs", "default"} => %{"api_key" => "synthetic-key"}}

    assert {:ok, room} =
             TestCallStartup.start_call(plan,
               credential_source: {TestTenantCredentialSource, {self(), bindings}}
             )

    caller = attach(plan, room, plan.entry_caller)
    assert_receive {:scribe_started, first}, 1_000

    assert {:error, %{code: :stt_source_already_attached}} =
             TestCallStartup.attach_caller(plan, room, nil)

    refute_received {:scribe_started, _}
    _receiver = attach(plan, room, plan.entry_receiver)
    assert_receive {:scribe_started, other}, 1_000
    refute first == other
    assert :ok = Wire.deliver(first, {:ready, "caller"})
    assert :ok = Wire.deliver(other, {:ready, "receiver"})
    TestCallStartup.await_ready(plan.room_id)

    assert {:error, %{code: :stt_source_already_attached}} =
             TestCallStartup.attach_caller(plan, room, nil)

    refute_received {:scribe_started, _}
    push(plan, room, caller, 1, :binary.copy(<<1, 0>>, 2_048))
    assert_receive {:scribe_audio, ^first, _}, 1_000

    command = command(plan, room, plan.entry_caller)
    monitor = Process.monitor(first)

    assert :ok =
             TestTransferConnection.run(command, fn ->
               Vxpipe.CallEngine.RoomAuthority.detach_connection(
                 caller.room_authority,
                 command,
                 self()
               )
             end)

    assert_receive {:DOWN, ^monitor, :process, ^first, _}, 1_000
    assert {:ok, _} = TestCallStartup.attach_caller(plan, room, nil)
    assert_receive {:scribe_started, replacement}, 1_000
    refute replacement in [first, other]
  end

  test "detachment retires a recognizer started outside the room before it can bind" do
    plan = plan()
    bindings = %{{plan.tenant_id, "elevenlabs", "default"} => %{"api_key" => "synthetic-key"}}

    opts = [
      credential_source: {TestTenantCredentialSource, {self(), bindings}},
      speech_runtime: TestCallStartup.speech_runtime()
    ]

    assert {:ok, room} = TestCallStartup.start_call(plan, opts)
    caller = attach(plan, room, plan.entry_caller)
    assert_receive {:scribe_started, wire}, 1_000
    assert :ok = Wire.deliver(wire, {:ready, "caller"})

    authority = caller.room_authority
    command = command(plan, room, plan.entry_receiver)

    assert {:ok, :human, {:planned, selected, participant, supervisor, token}, :main, _, _, _} =
             Vxpipe.CallEngine.RoomAuthority.attach_connection(
               authority,
               command,
               self(),
               nil,
               Process.monitor(authority)
             )

    assert {:error, %{code: :stt_source_already_attached}} =
             Vxpipe.CallEngine.attach_connection(%{command | connection_id: "other-receiver"})

    assert {:ok, runtime} =
             Vxpipe.CallEngine.PlanStartup.connection_speech_to_text(
               plan,
               participant,
               selected.startup_options
             )

    policy =
      room.incarnation_id
      |> Vxpipe.CallEngine.MediaPolicy.Authority.whereis()
      |> Vxpipe.CallEngine.MediaPolicy.Authority.snapshot()

    start = fn ->
      Vxpipe.CallEngine.ParticipantCapabilitySupervisor.start_speech_to_text(
        supervisor,
        authority,
        command,
        runtime.provider,
        runtime.media_ingress,
        nil,
        provider_private: runtime.provider_private,
        initial_policy: policy,
        attachment: token
      )
    end

    assert {:ok, capability, _} = start.()
    assert_receive {:scribe_started, pending}, 1_000
    ref = Process.monitor(capability)
    pending_ref = Process.monitor(pending)
    assert :ok = Vxpipe.CallEngine.RoomAuthority.detach_connection(authority, command, self())
    assert_receive {:DOWN, ^ref, :process, ^capability, _}, 1_000
    assert_receive {:DOWN, ^pending_ref, :process, ^pending, _}, 1_000
    assert {:error, _} = start.()
    refute_received {:scribe_started, _}
  end

  test "a failed child start during detach leaves the room available for reattachment" do
    plan = plan()
    bindings = %{{plan.tenant_id, "elevenlabs", "default"} => %{"api_key" => "synthetic-key"}}

    assert {:ok, room} =
             TestCallStartup.start_call(plan,
               credential_source: {TestTenantCredentialSource, {self(), bindings}}
             )

    caller = attach(plan, room, plan.entry_caller)
    assert_receive {:scribe_started, wire}, 1_000
    assert :ok = Wire.deliver(wire, {:ready, "caller"})
    authority = caller.room_authority
    command = command(plan, room, plan.entry_receiver)

    assert {:ok, :human, {:planned, _, _, supervisor, token}, :main, _, _, _} =
             Vxpipe.CallEngine.RoomAuthority.attach_connection(
               authority,
               command,
               self(),
               nil,
               Process.monitor(authority)
             )

    # Hold the real supervisor in initialization until detach reaches the tree.
    claim = make_ref()

    options = [
      attachment: token,
      owner: authority,
      incarnation_id: command.incarnation_id,
      connection_id: command.connection_id,
      capability_options: [
        tenant_id: command.tenant_id,
        room_id: command.room_id,
        participant_id: command.participant_id,
        connection_id: command.connection_id,
        provider_private: %Vxpipe.CallEngine.Speech.PrivateInit{pid: self(), token: claim}
      ],
      ingress_options: []
    ]

    tasks = start_supervised!(Task.Supervisor)

    start =
      Task.Supervisor.async_nolink(tasks, fn ->
        Vxpipe.CallEngine.ParticipantCapabilitySupervisor.start_child(
          supervisor,
          {Vxpipe.CallEngine.Capability.SpeechToText.ConnectionTree, options}
        )
      end)

    assert_receive {:"$gen_call", {tree, _} = from, {:claim, ^claim}}, 1_000
    request = :gen_server.send_request(authority, {:detach_connection, command, self()})
    await_stop(tree, System.monotonic_time(:millisecond) + 1_000)
    GenServer.reply(from, {:error, :unavailable})
    assert {:error, _} = Task.await(start)
    assert {:reply, :ok} = :gen_server.receive_response(request, 1_000)
    _receiver = attach(plan, room, plan.entry_receiver)
    assert_receive {:scribe_started, replacement}, 1_000
    assert :ok = Wire.deliver(replacement, {:ready, "replacement"})
    TestCallStartup.await_ready(plan.room_id)
  end

  defp await_stop(tree, deadline) do
    {:messages, messages} = Process.info(tree, :messages)

    unless Enum.any?(messages, &match?({:system, _, {:terminate, :shutdown}}, &1)) do
      assert System.monotonic_time(:millisecond) < deadline

      receive do
      after
        1 -> await_stop(tree, deadline)
      end
    end
  end
end
