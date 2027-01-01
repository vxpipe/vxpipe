defmodule Vxpipe.CallEngine.Capability.SpeechToText.FluxAttributionTest do
  use ExUnit.Case, async: true

  @moduletag :capture_log

  alias Vxpipe.CallEngine.{CallInvocation, Flow, FlowCompiler, PlanStartup}
  alias Vxpipe.CallEngine.Capability.SpeechToText
  alias Vxpipe.CallEngine.Speech.{Allocation, Channel, Event}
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

  test "a failed Flux dial reports one provider failure without opening an attempt" do
    handler = {__MODULE__, make_ref()}
    :ok = :telemetry.attach(handler, @failure, &__MODULE__.forward_dial/4, self())
    on_exit(fn -> :telemetry.detach(handler) end)

    runtime = runtime(:omitted)

    private =
      Keyword.update!(runtime.provider_private, :recognizer_private, fn inner ->
        Keyword.put(inner, :wire_module, Vxpipe.CallEngine.TestFailingSpeechToTextTransport)
      end)

    capability = start_recognizer(%{runtime | provider_private: private}, :omitted, true)
    monitor = Process.monitor(capability)
    assert_receive :test_failing_stt_start_attempted, 2_000
    assert_receive {:vxpipe_stt_unavailable, ^capability, _, :provider_failed}, 2_000
    assert_receive {:dial_failure, ^capability, %{count: 1}, metadata}, 2_000
    assert_receive {:DOWN, ^monitor, :process, ^capability, _}, 2_000
    assert metadata == %{capability: :stt, provider: :deepgram, category: :unavailable}
    refute_received {:dial_failure, ^capability, _, _}
    refute_received {:vxpipe_usage_observations, ^capability, _}
    refute_received :test_failing_stt_start_attempted
  end

  def forward_dial(_, measurements, metadata, observer),
    do: send(observer, {:dial_failure, self(), measurements, metadata})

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

  for stage <- [:before_ack, :after_ack] do
    @stage stage
    test "disconnect during detector startup accounts only for acknowledged usage (#{stage})" do
      {capability, transport, _} = start_connection(true, true)
      session = :sys.get_state(capability).session
      if @stage == :after_ack, do: acknowledge(capability, transport)
      assert {:ok, _, :preparing} = SpeechToText.readiness(capability)
      assert {:error, :busy} = GenServer.call(Session.provider(session), {:audio, <<0, 0>>})
      refute_received {:vxpipe_usage_observations, ^capability, _}
      disconnect(capability, transport)
      refute_received {:vxpipe_stt_signal, ^capability, _, %{kind: :connected}}

      if @stage == :after_ack do
        assert_received {:vxpipe_usage_observations, ^capability, [started, failed]}
        assert {started.outcome, failed.outcome} == {:in_progress, :failed}
        assert started.attempt_id == failed.attempt_id

        for observation <- [started, failed] do
          assert observation.provider.request_id == "delayed-ready"
          assert is_nil(observation.measurement)
        end
      end

      refute_received {:vxpipe_usage_observations, ^capability, _}
    end
  end

  test "a disconnect while the acknowledged ready event is in flight keeps usage" do
    {capability, transport, _} = start_connection(true, true)
    assert_receive {:loading, _}, 2_000
    monitor = Process.monitor(capability)
    wrapper = Session.provider(:sys.get_state(capability).session)
    inner = :sys.get_state(wrapper).inner
    channel = GenServer.whereis(Channel.address(inner))
    producer = Session.provider(inner)

    hook = fn
      observer,
      {:out, :ok, _,
       %{
         events: %{
           awaiting: %Event{
             kind: :ready,
             readiness: :provider_acknowledged,
             provider_request_id: "early"
           }
         }
       }},
      _ ->
        send(observer, :ready_in_flight)
        observer

      observer, {:in, {:DOWN, _, :process, ^producer, _}}, _ ->
        send(observer, :recognizer_down)
        :done

      observer, _, _ ->
        observer
    end

    :ok = :sys.install(channel, {hook, self()})
    :ok = :sys.suspend(wrapper)

    try do
      TestSpeechToTextTransport.deliver(
        transport,
        ~s({"type":"Connected","request_id":"early","sequence_id":0})
      )

      # The transport can receive Connected before the channel has started.
      # Only a ready event dispatched to the suspended wrapper is in flight.
      assert_receive :ready_in_flight, 2_000
      TestSpeechToTextTransport.disconnect(transport, :closed)
      assert_receive :recognizer_down, 2_000
    after
      :ok = :sys.resume(wrapper)
    end

    assert_receive {:DOWN, ^monitor, :process, ^capability, :provider_failed}, 2_000
    assert_received {:vxpipe_usage_observations, ^capability, [started, failed]}
    assert {started.outcome, failed.outcome} == {:in_progress, :failed}
    assert started.attempt_id == failed.attempt_id

    for record <- [started, failed] do
      assert record.provider.request_id == "early"
      assert is_nil(record.measurement)
    end

    refute_received {:vxpipe_usage_observations, ^capability, _}
    refute_received {:vxpipe_stt_signal, ^capability, _, %{kind: :connected}}
  end

  test "a stale recognizer acknowledgement cannot open an attempt" do
    {capability, transport, _} = start_connection(true, true)
    session = :sys.get_state(capability).session

    event = %Event{
      kind: :ready,
      readiness: :provider_acknowledged,
      sequence: 1,
      provider_request_id: "stale"
    }

    Channel.recognizer_acknowledged(%{session | generation: make_ref()}, event)
    Channel.recognizer_acknowledged(session, %{event | readiness: :initialized})
    Channel.recognizer_acknowledged(%{session | consumer: nil}, event)
    cancelled = %{session | consumer: self(), token: :atomics.new(1, [])}
    Allocation.cancel(cancelled)
    Channel.recognizer_acknowledged(cancelled, event)
    refute_received {:vxpipe_stt_acknowledged, ^cancelled, _}
    assert {:ok, _, :preparing} = SpeechToText.readiness(capability)
    disconnect(capability, transport)
    refute_received {:vxpipe_usage_observations, ^capability, _}
  end

  defp disconnect(capability, transport) do
    monitor = Process.monitor(capability)
    TestSpeechToTextTransport.disconnect(transport, :closed)
    assert_receive {:vxpipe_stt_unavailable, ^capability, _, :provider_failed}, 2_000
    assert_receive {:DOWN, ^monitor, :process, ^capability, :provider_failed}, 2_000
  end

  defp connect(mode, usage: usage?) do
    {capability, transport, provider} = start_connection(mode, usage?)
    if mode == true, do: send(acknowledge(capability, transport), :finish)
    assert_receive {:vxpipe_stt_signal, ^capability, _, %{kind: :connected}}, 2_000
    {capability, transport, provider}
  end

  defp start_connection(mode, usage?) do
    runtime = runtime(mode)
    capability = start_recognizer(runtime, mode, usage?)
    assert_receive {:test_stt_transport_started, transport, _}, 2_000
    {capability, transport, runtime.usage_provider}
  end

  defp start_recognizer(runtime, mode, usage?) do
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

  defp acknowledge(capability, transport) do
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
    loader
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
