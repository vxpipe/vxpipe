defmodule Vxpipe.CallEngine.Integration.SpeechPolicyReplacementTest do
  use ExUnit.Case, async: false

  alias Vxpipe.CallEngine
  alias Vxpipe.CallEngine.{TestCallStartup, TestSpeechPolicyRoom, TestTenantCredentialSource}
  alias Vxpipe.CallEngine.Capability.SpeechToText
  alias Vxpipe.CallEngine.Command.JoinParticipant
  alias Vxpipe.CallEngine.Media.Ingress
  alias Vxpipe.CallEngine.MediaPolicy.Authority
  alias Vxpipe.CallEngine.Readiness.Collector
  alias Vxpipe.Providers.Deepgram.{STTSession, STTSocket}

  @moduletag :live_providers
  @moduletag :live_deepgram
  @moduletag :capture_log

  @tag :live_stt_policy_replacement
  test "a permission change replaces one Flux socket only after the previous wire closes" do
    plan =
      TestSpeechPolicyRoom.compile_plan(
        media_policy: %{save_transcripts: true},
        restrictor?: true,
        restriction: %{save_transcripts: false}
      )

    caller = Map.fetch!(plan.participants, plan.entry_caller)
    receiver = Map.fetch!(plan.participants, plan.entry_receiver)
    restrictor = Map.fetch!(plan.participants, "restrictor")
    counter = :atomics.new(1, [])

    settings = [
      enabled: true,
      wire_module: __MODULE__,
      wire_options: [observer: self(), counter: counter],
      media_ingress: [
        maximum_frames: 8,
        maximum_bytes: 1024,
        maximum_age_ms: 1_000,
        maximum_consecutive_overflows: 2
      ]
    ]

    assert {:ok, room} =
             TestCallStartup.start_call(plan,
               credential_source: {__MODULE__, self()},
               speech_runtime: [speech_to_text: [providers: %{STTSession => settings}]]
             )

    source = TestSpeechPolicyRoom.attach(plan, room, caller, "live-policy-caller")
    _receiver = TestSpeechPolicyRoom.attach(plan, room, receiver, "live-policy-receiver")
    assert_receive {:policy_socket, 1, first}, 10_000
    ref = Process.monitor(first)
    room_id = plan.room_id
    assert_receive {:test_call_ready, ^room_id}, 10_000
    assert {:ok, resources} = Ingress.readiness_resources(source.media_ingress)
    capability = Enum.find(resources, &(&1.kind == :speech_to_text)).instance
    authority = Authority.whereis(room.incarnation_id)
    present = Authority.snapshot(authority).present_participant_ids

    assert {:ok, candidate} =
             Authority.preview_presence(authority, MapSet.put(present, restrictor.participant_id))

    options = [
      owner: self(),
      attempt_id: "live-policy",
      deadline_ms: System.monotonic_time(:millisecond) + 15_000
    ]

    assert {:ok, %{change: :replace, resources: [resource]}} =
             SpeechToText.prepare_policy(capability, candidate, options)

    receive do
      {:DOWN, ^ref, :process, ^first, _} -> :ok
      {:policy_opening, 2} -> flunk("replacement attempted before the original socket stopped")
    after
      5_000 -> flunk("original socket did not close")
    end

    assert_receive {:policy_socket, 2, second}, 10_000
    refute first == second

    collector =
      start_supervised!(
        {Collector,
         Keyword.merge(options, incarnation_id: room.incarnation_id, resources: [resource])}
      )

    assert_receive {:vxpipe_readiness_changed, ^collector, %{status: :ready}}, 10_000

    assert {:ok, join} =
             JoinParticipant.new(
               tenant_id: plan.tenant_id,
               actor_id: plan.actor_id,
               room_id: plan.room_id,
               participant_id: restrictor.participant_id,
               role: :human,
               deadline: DateTime.add(DateTime.utc_now(), 5, :second)
             )

    assert {:ok, _} = CallEngine.join_participant(join)
    assert {:ok, installed, :ready} = SpeechToText.readiness(capability)
    assert installed.generation == resource.generation
    assert Authority.snapshot(authority) == candidate.snapshot
    assert :atomics.get(counter, 1) == 2
  end

  @behaviour CallEngine.CredentialSource
  @impl true
  def resolve(observer, tenant, "deepgram" = provider, "default" = name) do
    bindings = %{
      {tenant, provider, name} => %{"api_key" => System.fetch_env!("DEEPGRAM_API_KEY")}
    }

    TestTenantCredentialSource.resolve({observer, bindings}, tenant, provider, name)
  end

  # Even a failed adoption cannot open a third billable recovery connection.
  def start_link(options) do
    wire = Keyword.fetch!(options, :transport_options)
    observer = Keyword.fetch!(wire, :observer)
    count = :atomics.add_get(Keyword.fetch!(wire, :counter), 1, 1)

    if count <= 2 do
      send(observer, {:policy_opening, count})

      with {:ok, socket} <- STTSocket.start_link(options) do
        send(observer, {:policy_socket, count, socket})
        {:ok, socket}
      end
    else
      {:error, :connection_limit}
    end
  end

  defdelegate send_audio(socket, audio), to: STTSocket
  defdelegate force_end_turn(socket), to: STTSocket
  defdelegate close(socket), to: STTSocket
end
