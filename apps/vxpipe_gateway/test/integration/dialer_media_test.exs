defmodule Vxpipe.Gateway.DialerMediaIntegrationTest do
  use ExUnit.Case, async: false
  alias ExWebRTC.{MediaStreamTrack, PeerConnection}
  alias Vxpipe.CallEngine
  alias Vxpipe.CallEngine.{Flow, CallInvocation, FlowCompiler}
  alias Vxpipe.CallEngine.LiveInspection.Buffer
  alias Vxpipe.Gateway.SessionSupervisor
  alias Vxpipe.Gateway.WebRTC.{Connection, ConnectionSupervisor}
  @moduletag integration: true, capture_log: true

  setup do
    phone = fn number ->
      %{
        type: "human",
        connection: %{
          service: "primary-phone",
          mode: "dial",
          number: number,
          caller_id: %{type: "number", number: "+15550001201"}
        }
      }
    end

    source = %{
      schema_version: Flow.schema_version(),
      wait_sounds: %{call_setup: nil},
      incoming_call: %{caller: "caller", handled_by: "desk", phone_handler: %{fallback: "backup"}},
      defaults: %{
        model_type: "llm",
        capabilities: %{text_to_speech: %{provider: "morse_code", model: "morse"}}
      },
      participants: %{
        "caller" => %{
          type: "human",
          connection: %{service: "web", mode: "receive", admission: "start_call"}
        },
        "__entry__" => %{
          type: "entry",
          wait_for_key_ms: 10000,
          on_no_key: "handoff",
          keypad_actions: %{caller: %{"1" => %{type: "transfer", participant: "alternate"}}}
        },
        "alternate" => phone.("+15550001003"),
        "desk" => phone.("+15550001001"),
        "backup" => phone.("+15550001002")
      }
    }

    assert {:ok, flow} = Flow.new(source, resource_id: "direct", revision: 1)

    assert {:ok, invocation} =
             CallInvocation.new(%{flow: %{id: "direct", revision: 1}, transport: %{type: "web"}},
               tenant_id: "tenant",
               actor_id: "actor",
               call_id: unique_id("call"),
               room_id: unique_id("room")
             )

    assert {:ok, plan} = FlowCompiler.compile(flow, invocation, %{host_tools: %{}})

    assert %{keypad_actions: [%{key: "1", pressed_by: :caller}], wait_for_key_ms: 10_000} =
             Map.fetch!(plan.participants, "__entry__")

    plan = %{plan | origin: :flow_editor_dialer}
    buffer = start_supervised!(Buffer.dialer(plan, self(), DateTime.add(DateTime.utc_now(), 90)))

    assert {:ok, room} =
             CallEngine.TestCallStartup.start_call(plan,
               dialer_buffer: buffer,
               dialer_meter: self(),
               outbound_leg_connector: {CallEngine.TestOutboundLegConnector, self()}
             )

    caller = Map.fetch!(plan.participants, plan.entry_caller).participant_id
    proof = make_ref()

    binding = [
      tenant_id: plan.tenant_id,
      actor_id: plan.actor_id,
      room_id: plan.room_id,
      incarnation_id: room.incarnation_id,
      participant_id: caller,
      dialer: {self(), proof},
      tool_visibility: plan.tool_visibility
    ]

    assert {:ok, session} = SessionSupervisor.issue(binding, 30_000)
    %{session: session, proof: proof, room: room, caller: caller}
  end

  test "a failed negotiation retires its registered transport before it can serve media", %{
    session: session,
    proof: proof
  } do
    monitor = Process.monitor(session.admission_owner)
    offer = %ExWebRTC.SessionDescription{type: :offer, sdp: "invalid"}

    assert {:error, :connection_start_failed} =
             ConnectionSupervisor.accept_offer(session.session_id, offer, dialer_proof: proof)

    owner = session.admission_owner
    assert_receive {:dialer_transport, ^proof, ^owner, root}
    transport = Process.monitor(root)
    assert_receive {:DOWN, ^transport, :process, ^root, _}, 5_000
    assert_receive {:DOWN, ^monitor, :process, _, _}, 5_000
    refute_received {:dialer_media, ^proof, _, _, :connected}
    refute_received {:dialer_media, ^proof, _, _, :ready}
    refute_received {:test_outbound_leg_connect, _, _, _}

    assert {:error, :not_found} =
             ConnectionSupervisor.accept_offer(session.session_id, offer, dialer_proof: proof)
  end

  test "a private gathered offer negotiates audio and drives Entry before bot-ready", ctx do
    %{session: session, proof: proof, room: room} = ctx
    client = start_supervised!({PeerConnection, [ice_servers: []]})
    :ok = PeerConnection.controlling_process(client, self())
    {:ok, channel} = PeerConnection.create_data_channel(client, "chat", ordered: true)

    {:ok, _} =
      PeerConnection.add_transceiver(client, MediaStreamTrack.new(:audio), direction: :sendrecv)

    {:ok, offer} = PeerConnection.create_offer(client)
    :ok = PeerConnection.set_local_description(client, offer)
    assert_receive {:ex_webrtc, ^client, {:ice_gathering_state_change, :complete}}, 5_000
    gathered = PeerConnection.get_local_description(client)

    assert {:error, :not_found} =
             ConnectionSupervisor.accept_offer(session.session_id, gathered, [])

    opts = [dialer_proof: proof]

    assert {:ok, id, answer} =
             ConnectionSupervisor.accept_offer(session.session_id, gathered, opts)

    assert_receive {:dialer_transport, ^proof, _, transport}

    assert {:error, :already_claimed} =
             ConnectionSupervisor.accept_offer(session.session_id, gathered, opts)

    assert {:error, :connection_not_found} = ConnectionSupervisor.add_ice_candidates(id, [])
    refute_received {:test_outbound_leg_connect, _, _, _}
    :ok = PeerConnection.set_remote_description(client, answer)
    assert_receive {:dialer_media, ^proof, peer, ^id, :connected}, 5_000
    ref = channel.ref
    assert_receive {:ex_webrtc, ^client, {:data_channel_state_change, ^ref, :open}}, 5_000
    assert {:ok, _, :ready} = Connection.readiness(id)
    assert {:ok, _, :ready} = Connection.input_readiness(id)
    refute_received {:dialer_media, ^proof, _, _, :ready}
    activation = menu(ctx, id, System.monotonic_time(:millisecond) + 2_000)

    event = %{
      connection_id: id,
      expected_activation_id: activation,
      event_id: "one",
      source: :webrtc
    }

    assert {:ok, :started} =
             CallEngine.keypad_input(
               room.tenant_id,
               room.room_id,
               room.incarnation_id,
               ctx.caller,
               "1",
               event
             )

    assert_receive {:test_outbound_leg_connect, _, request, _}, 5_000
    assert request.to == "+15550001003"
    assert request.from == "+15550001201"
    assert <<_::256>> = request.dialer_operation
    refute_received {:test_outbound_leg_connect, _, _, _}
    m = Process.monitor(transport)
    sm = Process.monitor(session.admission_owner)
    Process.exit(peer, :kill)
    assert_receive {:DOWN, ^m, :process, ^transport, _}, 5_000
    assert_receive {:DOWN, ^sm, :process, _, _}, 5_000
  end

  defp menu(ctx, id, deadline) do
    room = ctx.room
    assert System.monotonic_time(:millisecond) < deadline

    case CallEngine.dialer_activation(
           room.tenant_id,
           room.room_id,
           room.incarnation_id,
           ctx.caller,
           id
         ) do
      {:ok, "waiting"} ->
        receive do
          {:dialer_changed, _} -> menu(ctx, id, deadline)
        after
          10 -> menu(ctx, id, deadline)
        end

      {:ok, activation} ->
        activation
    end
  end

  defp unique_id(prefix), do: "#{prefix}-#{System.unique_integer([:positive, :monotonic])}"
end
