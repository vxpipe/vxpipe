defmodule Vxpipe.CallEngine.Capability.SpeechToText.FluxAttributionTest do
  use ExUnit.Case, async: true

  @moduletag :capture_log

  alias Vxpipe.CallEngine.{CallInvocation, Flow, FlowCompiler, PlanStartup}
  alias Vxpipe.CallEngine.Capability.SpeechToText
  alias Vxpipe.CallEngine.Speech.{CapabilityTree, ConversationalSTT, Session, SileroPoolFixture}
  alias Vxpipe.CallEngine.{TestSpeechToTextTransport, TestTenantCredentialSource, TestTurnCall}
  alias Vxpipe.Providers.Deepgram.STTSession

  @failure [:vxpipe, :call_engine, :provider, :failure]

  for mode <- [:omitted, false, true] do
    @mode mode
    test "Flux disconnect reports only bounded Deepgram telemetry without usage (vad=#{mode})" do
      {capability, transport, _provider} = connect(@mode, usage: false)
      handler = {__MODULE__, make_ref()}

      :ok =
        :telemetry.attach(handler, @failure, &__MODULE__.forward_failure/4, {self(), capability})

      on_exit(fn -> :telemetry.detach(handler) end)

      disconnect(capability, transport)
      assert_received {:stt_failure, %{count: 1}, metadata}
      assert metadata == %{capability: :stt, provider: :deepgram, category: :unavailable}
      refute_received {:stt_failure, _, _}
    end

    test "Flux disconnect before audio retains readiness evidence on both usage records (vad=#{mode})" do
      {capability, transport, provider} = connect(@mode, usage: true)
      disconnect(capability, transport)

      assert_received {:vxpipe_usage_observations, ^capability, [started, failed]}
      assert {started.outcome, failed.outcome} == {:in_progress, :failed}
      assert started.attempt_id == failed.attempt_id
      assert provider.name == "deepgram"
      assert provider.model == "flux-general-en"
      assert is_binary(provider.integration_id)
      assert is_nil(started.measurement)
      assert is_nil(failed.measurement)
      expected_id = if @mode == true, do: "delayed-ready", else: "fixture-ready"
      assert started.provider.request_id == expected_id
      assert failed.provider.request_id == expected_id
      assert started.provider == %{provider | request_id: expected_id}
      assert failed.provider == started.provider
      refute_received {:vxpipe_usage_observations, ^capability, _}
    end
  end

  for scenario <- [:terminal, :expiry, :replaced] do
    @scenario scenario
    test "disconnect with #{scenario} emits one failure and one failed usage attempt" do
      {capability, transport, _provider} = connect(:omitted, usage: true)
      handler = {__MODULE__, make_ref()}

      :ok =
        :telemetry.attach(handler, @failure, &__MODULE__.forward_failure/4, {self(), capability})

      on_exit(fn -> :telemetry.detach(handler) end)
      exercise(@scenario, capability, transport)

      assert_received {:vxpipe_usage_observations, ^capability, [started, failed]}
      assert {started.outcome, failed.outcome} == {:in_progress, :failed}
      assert started.attempt_id == failed.attempt_id
      assert started.provider.request_id == "fixture-ready"
      assert failed.provider == started.provider
      refute_received {:vxpipe_usage_observations, ^capability, _}

      assert_received {:stt_failure, %{count: 1},
                       %{capability: :stt, provider: :deepgram, category: :unavailable}}

      refute_received {:stt_failure, _, _}
    end
  end

  defp exercise(:terminal, capability, transport), do: disconnect(capability, transport)

  defp exercise(scenario, capability, transport) do
    send(capability, {:caller_recovery_enabled, self(), true})
    _ = :sys.get_state(capability)
    TestSpeechToTextTransport.disconnect(transport, :closed)
    assert_receive {:vxpipe_stt_stalled, ^capability, _, session, :provider_failed, offset}, 2_000

    case scenario do
      :expiry ->
        monitor = Process.monitor(capability)
        send(capability, {:caller_recovery_failure_expired, session, offset})
        assert_receive {:vxpipe_stt_unavailable, ^capability, _, :provider_failed}, 2_000
        assert_receive {:DOWN, ^monitor, :process, ^capability, :provider_failed}, 2_000

      :replaced ->
        assert {:ok, replacement} =
                 SpeechToText.replace_stalled(capability, session, :provider_failed, offset)

        refute replacement.generation == session.generation
        assert_receive {:test_stt_transport_started, replacement_wire, _}, 2_000
        refute replacement_wire == transport
        assert_receive {:vxpipe_stt_signal, ^capability, _, %{kind: :connected}}, 2_000
        send(capability, {:caller_recovery_failure_expired, session, offset})
        assert {:ok, _, :ready} = SpeechToText.readiness(capability)
        refute_received {:vxpipe_stt_unavailable, ^capability, _, _}
    end
  end

  def forward_failure(_event, measurements, metadata, {observer, capability}) do
    if self() == capability, do: send(observer, {:stt_failure, measurements, metadata})
  end

  defp disconnect(capability, transport) do
    monitor = Process.monitor(capability)
    TestSpeechToTextTransport.disconnect(transport, :closed)
    assert_receive {:vxpipe_stt_unavailable, ^capability, _, :provider_failed}, 2_000
    assert_receive {:DOWN, ^monitor, :process, ^capability, :provider_failed}, 2_000
  end

  defp connect(mode, usage: usage?) do
    runtime = runtime(mode)
    assert {ConversationalSTT, _options} = runtime.provider
    tree = start_supervised!({CapabilityTree, owner: self()})

    private =
      if mode == true,
        do: Keyword.put(runtime.provider_private, :activity_options, delayed_detector()),
        else: runtime.provider_private

    usage =
      if usage? do
        [
          call_id: runtime.call_id,
          participant_id: runtime.participant_id,
          activation_id: runtime.activation_id,
          provider: runtime.usage_provider
        ]
      end

    capability =
      start_supervised!(
        {SpeechToText,
         [
           owner: self(),
           tenant_id: "tenant-demo",
           room_id: "room-demo",
           incarnation_id: "incarnation-demo",
           participant_id: runtime.participant_id,
           connection_id: "connection-demo",
           speech_scope: CapabilityTree.scope(tree),
           provider: runtime.provider,
           provider_private: private,
           usage: usage
         ]}
      )

    assert_receive {:test_stt_transport_started, transport, _}, 2_000
    if mode == true, do: release_detector_after_ready(capability, transport)
    assert_receive {:vxpipe_stt_signal, ^capability, _, %{kind: :connected}}, 2_000
    {capability, transport, runtime.usage_provider}
  end

  defp delayed_detector do
    parent = self()

    SileroPoolFixture.options(__MODULE__,
      load: fn ->
        send(parent, {:loading, self()})

        receive do
          :finish -> {:ok, :offline_model}
        end
      end,
      classify: fn _, stream, _ -> {:ok, stream, [0.0]} end
    )
  end

  defp release_detector_after_ready(capability, transport) do
    assert_receive {:loading, loader}, 2_000
    wrapper = Session.provider(:sys.get_state(capability).session)

    hook = fn
      observer, {:in, {:vxpipe_speech, %{kind: :ready}}}, _ ->
        send(observer, :recognizer_ready)
        :done

      observer, _, _ ->
        observer
    end

    :ok = :sys.install(wrapper, {hook, self()})

    TestSpeechToTextTransport.deliver(
      transport,
      ~s({"type":"Connected","request_id":"delayed-ready","sequence_id":0})
    )

    assert_receive :recognizer_ready, 2_000
    assert :ok = GenServer.call(wrapper, :synchronize)
    assert {:ok, _, :preparing} = SpeechToText.readiness(capability)
    send(loader, :finish)
  end

  defp runtime(mode) do
    selection = %{
      provider: "deepgram",
      model: "flux-general-en",
      options: %{encoding: "linear16", sample_rate: 16_000}
    }

    selection = if mode == :omitted, do: selection, else: Map.put(selection, :vad, mode)
    source = TestTurnCall.flow(speech_to_text: selection)
    assert {:ok, flow} = Flow.new(source, resource_id: "example", revision: 1)

    assert {:ok, invocation} =
             CallInvocation.new(
               %{flow: %{id: "example", revision: 1}, transport: %{type: "web"}},
               tenant_id: "tenant-demo",
               actor_id: "actor-demo"
             )

    assert {:ok, plan} = FlowCompiler.compile(flow, invocation, %{host_tools: %{}})
    caller = Map.fetch!(plan.participants, "caller")

    assert caller.capabilities.speech_to_text.vad == (mode == true)

    entries = %{caller: caller, receiver: Map.fetch!(plan.participants, "receiver")}
    bindings = %{{plan.tenant_id, "deepgram", "default"} => %{"api_key" => "offline-fixture"}}

    wire = [
      wire_module: TestSpeechToTextTransport,
      wire_options: [observer: self(), ready_on_start: mode != true]
    ]

    assert {:ok, runtimes} =
             PlanStartup.entry_speech(plan, entries,
               credential_source: {TestTenantCredentialSource, {self(), bindings}},
               speech_to_text: [providers: %{STTSession => wire}]
             )

    Map.fetch!(runtimes, caller.participant_id)
  end
end
