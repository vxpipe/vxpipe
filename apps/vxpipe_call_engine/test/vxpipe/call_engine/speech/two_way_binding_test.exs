defmodule Vxpipe.CallEngine.Speech.TwoWayBindingTest do
  use ExUnit.Case, async: true
  @moduletag :capture_log

  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.PlanStartup.{SpeechProviderResolution, SpeechToSpeechActivation}
  alias Vxpipe.CallEngine.Speech.{CapabilityTree, NativeBinding, Offering, Session}

  alias Vxpipe.CallEngine.{
    ProviderCredential,
    SpeechToSpeechRuntime,
    TestCallStartup,
    TestGoogleSTSTransport,
    TestGPTLiveTransport,
    TestTenantCredentialSource
  }

  alias Vxpipe.Providers.Google.{DuplexSession, STSSession, TTSSession}

  alias Vxpipe.Providers.OpenAI.GPTLiveSession
  alias Vxpipe.CallEngine.TestElevenLabsRealtimeTransport, as: RealtimeWire
  alias Vxpipe.CallEngine.Speech.Realtime.RealtimeOpening
  alias Vxpipe.Providers.ElevenLabs.RealtimeSession
  alias Vxpipe.Providers.FishAudio
  alias Vxpipe.CallEngine.TestFishLiveWire, as: LiveWire

  @kind :speech_to_speech
  @activation %SpeechToSpeechActivation{
    system_prompt: "private-prompt",
    opening: {:fixed, "Welcome"},
    tools: [
      %{
        name: "echo",
        description: "Return its input",
        input_schema: %{"type" => "object", "properties" => %{}}
      }
    ]
  }

  @google [
    {"gemini-live-1", STSSession},
    {"gemini-4-live", STSSession},
    {"gemini-3.8-live", STSSession},
    {"gemini-live-duplex-1", DuplexSession}
  ]
  @openai [
    {"gpt-live-1", "gpt-5"},
    {"gpt-live-1.1", "gpt-6-luna"},
    {"gpt-live-1.2", "gpt-6-luna"}
  ]

  @elevenlabs ~w(eleven_realtime_v1_mini eleven_realtime_v1_max)
  @fish [
    {"realtime-1-mini", FishAudio.RealtimeSession, :fish_audio, RealtimeWire},
    {"live-3", FishAudio.LiveSession, :fish_audio, LiveWire}
  ]

  @sessions Enum.map(@google, fn {model, session} ->
              {model, session, :google, TestGoogleSTSTransport}
            end) ++
              Enum.map(@openai, fn {model, _} ->
                {model, GPTLiveSession, :openai, TestGPTLiveTransport}
              end) ++
              Enum.map(@elevenlabs, fn model ->
                {model, RealtimeSession, :elevenlabs, RealtimeWire}
              end) ++ @fish

  for {model, session, provider, transport} <- @sessions do
    describe model do
      @describetag id: model,
                   session: session,
                   provider: provider,
                   host: Atom.to_string(provider),
                   transport: transport,
                   activation:
                     if(session == FishAudio.LiveSession, do: :speech_with_llm, else: @activation)

      test "activation preserves the exact offering and credential but keeps the prompt and tools private",
           ctx do
        assert {:ok, {session, config} = prepared, settings} = prepare(ctx)
        assert session == ctx.session

        assert %NativeBinding{offer: %Offering{capability: :sts} = offer, config: ^config} =
                 settings[:speech_binding]

        assert offer.session == session and offer.id == ctx.id
        assert settings[:credential_identity]["version"] == 1
        assert is_reference(config.speech_ref)
        proof = settings[:speech_binding]

        refute NativeBinding.authorized?(session, proof.descriptor,
                 config: config,
                 speech_binding: proof
               )

        assert {:ok, {^session, public}, private} =
                 SpeechToSpeechRuntime.provider(prepared, settings, ctx.activation)

        assert {:ok, descriptor} = session.configure(public)
        assert descriptor.response_start?
        assert descriptor.usage_identity.model == ctx.id
        assert descriptor.usage_identity.provider == ctx.provider
        assert NativeBinding.authorized?(session, descriptor, private)
        refute NativeBinding.authorized?(session, %{descriptor | response_start?: false}, private)
        final = private[:config]
        assert final.speech_ref == config.speech_ref

        if ctx.activation == :speech_with_llm do
          assert final === config
          refute Map.has_key?(final, :system_prompt)
          refute Map.has_key?(final, :tools)
        else
          assert final.system_prompt == expected_prompt(ctx)

          assert [%{"name" => "echo", "parametersJsonSchema" => %{"type" => "object"}}] =
                   final.tools
        end

        assert :ok = offer.protocol.validate(final)
        altered = Keyword.put(settings, :speech_binding, private[:speech_binding])

        assert {:error, _} =
                 SpeechToSpeechRuntime.provider({session, final}, altered, ctx.activation)

        if session == DuplexSession, do: assert(final.opening == @activation.opening)

        for value <- [public, descriptor, private, settings] do
          refute inspect(value) =~ "private-prompt"
          refute inspect(value) =~ "same-test-value"
        end

        assert {:ok, [name: host, model: id]} =
                 SpeechToSpeechRuntime.usage_identity(session, public)

        assert host == ctx.host and id == ctx.id
      end

      test "activation refuses a substituted tenant, version, attempt, transport or prompt",
           ctx do
        assert {:ok, {session, config} = prepared, settings} = prepare(ctx)
        assert %NativeBinding{} = settings[:speech_binding]

        for {tenant, version} <- [{"two", 1}, {"one", 2}, {"one", 1}] do
          assert {:ok, {^session, other}, _} = prepare(ctx, tenant: tenant, version: version)

          assert {:error, :invalid_configuration} =
                   SpeechToSpeechRuntime.provider({session, other}, settings, ctx.activation)
        end

        assert {:error, :invalid_configuration} =
                 SpeechToSpeechRuntime.provider(
                   {session, Map.put(config, :system_prompt, "other")},
                   settings,
                   ctx.activation
                 )

        for altered <- [
              [],
              Keyword.delete(settings, :speech_binding),
              Keyword.delete(settings, :credential_identity),
              Keyword.update!(settings, :credential_identity, &Map.put(&1, "version", 2)),
              Keyword.update!(settings, :credential_identity, &Map.put(&1, "version", 1.0)),
              Keyword.put(settings, :wire_module, ctx.transport),
              Keyword.put(settings, :transport, :other),
              Keyword.put(settings, :system_prompt, "overridden")
            ] do
          assert {:error, :invalid_configuration} =
                   SpeechToSpeechRuntime.provider(prepared, altered, ctx.activation)
        end
      end

      test "no credential is resolved for a crossed transport and no unavailable pin can fall back",
           ctx do
        for overrides <- [
              [wire_module: ctx.transport],
              [api_module: __MODULE__],
              [api_options: []],
              [api_key: "other"],
              [transport: nil]
            ] do
          assert {:error, :unsupported_speech_to_speech_configuration} =
                   prepare(ctx, overrides: overrides)
        end

        refute_received {:tenant_credential_resolved, _, _, _}

        for options <- [
              [pins: %{}],
              [pins: %{{ctx.host, "default"} => %{"id" => "wrong"}}],
              [credential: [provider: "other"]],
              [credential: [tenant_id: "other"]],
              [credential: [name: "other"]],
              [credential: [auth_kind: "oauth"]],
              [credential: [payload: %{"api_key" => ""}]],
              [missing: true]
            ] do
          assert {:error, :unsupported_speech_to_speech_configuration} = prepare(ctx, options)
        end
      end

      test "authorized activation starts only the bound wire, receives its own acknowledgement and closes",
           ctx do
        assert {:ok, prepared, settings} = prepare(ctx)

        assert {:ok, {session, public}, private} =
                 SpeechToSpeechRuntime.provider(prepared, settings, ctx.activation)

        assert {:ok, descriptor} = session.configure(public)

        fixture = TestCallStartup.sts_transport(private, transport_options(ctx))

        assert NativeBinding.authorized?(session, descriptor, fixture)

        for changed <- [
              Keyword.delete(fixture, :wire_module),
              Keyword.put(fixture, :wire_module, __MODULE__),
              Keyword.put(fixture, :wire_options, []),
              [wire_module: __MODULE__] ++ fixture,
              Keyword.delete(fixture, :speech_binding),
              Keyword.put(fixture, :unexpected, true),
              Keyword.update!(fixture, :speech_binding, &%{&1 | phase: :pending})
            ] do
          refute NativeBinding.authorized?(session, descriptor, changed)
        end

        tree = start_supervised!({CapabilityTree, owner: self()})

        assert {:ok, allocation, :starting} =
                 Session.start(CapabilityTree.scope(tree),
                   provider: session,
                   options: public,
                   private: fixture
                 )

        {wire, monitor} = acknowledge(ctx, allocation)
        assert_receive {:vxpipe_speech, %{session: ^allocation, kind: :ready} = ready}, 1_000
        assert :ok = Session.ack(allocation, ready)
        assert :ok = Session.close(allocation)
        assert_receive {:DOWN, ^monitor, :process, ^wire, _}, 1_000
      end

      test "allocation refuses a changed prompt, missing proof or injected socket before readiness",
           ctx do
        assert {:ok, prepared, settings} = prepare(ctx)
        assert %NativeBinding{} = settings[:speech_binding]

        assert {:ok, {session, public}, private} =
                 SpeechToSpeechRuntime.provider(prepared, settings, ctx.activation)

        assert {:ok, descriptor} = session.configure(public)

        options = transport_options(ctx)
        fixture = TestCallStartup.sts_transport(private, options)

        for bad <- [
              Keyword.delete(fixture, :speech_binding),
              Keyword.update!(fixture, :config, &Map.put(&1, :system_prompt, "changed")),
              options ++ private
            ] do
          # A closed notification can precede release of the allocation slot.
          tree = start_supervised!({CapabilityTree, owner: self()}, id: make_ref())
          scope = CapabilityTree.scope(tree)
          refute NativeBinding.authorized?(session, descriptor, bad)

          assert {:ok, allocation, :starting} =
                   Session.start(scope, provider: session, options: public, private: bad)

          assert_receive {:vxpipe_speech_closed, ^allocation, :initialization_failed}, 1_000
          refute_received {:test_google_sts_started, _, _}
          refute_received {:test_gpt_live_started, _, _}
          refute_received {:live_wire, _}
          refute_received {:realtime_wire, _}
          refute_received {:realtime_request, _}
        end
      end
    end
  end

  @tag :fish_lookup
  test "an unchecked Fish model fails before credential lookup" do
    for id <- ["live-4", "realtime-1", "s2.1-pro"] do
      selection = %CapabilitySelection{
        provider: "fish_audio",
        model: id,
        kind: @kind,
        options: %{},
        provider_options: %{},
        credential_name: "default"
      }

      assert {:error, :unsupported_speech_to_speech_configuration} =
               SpeechProviderResolution.resolve_provider(
                 selection,
                 "tenant",
                 [credential_source: {TestTenantCredentialSource, {self(), %{}}}],
                 @kind
               )
    end

    refute_received {:tenant_credential_resolved, _, _, _}
  end

  for {model, session, provider, transport} <- @fish do
    @tag id: model, host: "fish_audio", provider: provider, transport: transport, session: session
    test "#{model} cannot accept the other reply owner or bootstrap a sibling socket", ctx do
      assert {:ok, {session, config} = prepared, settings} = prepare(ctx)

      {valid, invalid} =
        if session == FishAudio.LiveSession,
          do: {:speech_with_llm, @activation},
          else: {@activation, :speech_with_llm}

      for {selected, opts} <- [
            {prepared, settings},
            {{session, [api_key: "fixture", model: ctx.id]}, []}
          ] do
        assert {:ok, {^session, _}, _} = SpeechToSpeechRuntime.provider(selected, opts, valid)

        assert {:error, :invalid_configuration} =
                 SpeechToSpeechRuntime.provider(selected, opts, invalid)
      end

      sibling = Enum.find(@fish, fn {id, _, _, _} -> id != ctx.id end)
      {_, other, _, _} = sibling

      assert {:error, :invalid_configuration} =
               SpeechToSpeechRuntime.provider({other, config}, settings, valid)

      for packet <- invalid_fish_handshakes(session) do
        assert {:ok, selected, fresh} = prepare(ctx)

        assert {:ok, {^session, public}, private} =
                 SpeechToSpeechRuntime.provider(selected, fresh, valid)

        fixture = TestCallStartup.sts_transport(private, transport_options(ctx))
        tree = start_supervised!({CapabilityTree, owner: self()}, id: make_ref())

        assert {:ok, allocation, :starting} =
                 Session.start(CapabilityTree.scope(tree),
                   provider: session,
                   options: public,
                   private: fixture
                 )

        {wire, monitor} = reject_handshake(ctx, allocation, packet)
        assert_receive {:vxpipe_speech_closed, ^allocation, _}, 1_000
        assert_receive {:DOWN, ^monitor, :process, ^wire, _}, 1_000
        refute_received {:vxpipe_speech, %{session: ^allocation, kind: :ready}}
        refute_received {:live_wire, _}
        refute_received {:realtime_wire, _}
      end
    end
  end

  defp invalid_fish_handshakes(FishAudio.RealtimeSession), do: [:live_model]

  defp invalid_fish_handshakes(FishAudio.LiveSession) do
    start = %{
      "type" => "session.started",
      "audio" => %{
        "encoding" => "pcm_s16le",
        "sample_rate" => 16_000,
        "output_sample_rate" => 24_000
      },
      "limits" => %{
        "max_session_s" => 1800,
        "idle_s" => 30,
        "max_text_bytes" => 4096,
        "max_message_bytes" => 131_072
      }
    }

    [
      %{"type" => "session.updated", "session" => %{"model" => "realtime-1-mini"}},
      put_in(start, ["audio", "sample_rate"], 24_000),
      put_in(start, ["audio", "output_sample_rate"], 16_000),
      put_in(start, ["audio", "encoding"], "pcm_u8"),
      put_in(start, ["limits", "max_session_s"], 0),
      put_in(start, ["limits", "idle_s"], -1),
      put_in(start, ["limits", "max_text_bytes"], 3),
      put_in(start, ["limits", "max_message_bytes"], 1023),
      Map.put(start, "turns", %{"transcription" => false}),
      Map.delete(start, "limits")
    ]
  end

  defp reject_handshake(%{session: FishAudio.LiveSession}, allocation, packet) do
    {wire, monitor} = fish_live_setup(allocation)
    LiveWire.deliver(wire, packet)
    {wire, monitor}
  end

  defp reject_handshake(ctx, allocation, :live_model) do
    {wire, monitor, setup} = fish_realtime_setup(ctx, allocation)

    RealtimeWire.deliver(wire, %{
      "type" => "session.updated",
      "session" => Map.put(setup, "model", "live-3")
    })

    {wire, monitor}
  end

  for model <- @elevenlabs do
    @tag :eleven_handshake
    @tag id: model, host: "elevenlabs", provider: :elevenlabs, session: RealtimeSession
    test "#{model} cannot open with a missing or crossed model, media or turn policy", ctx do
      sibling = Enum.find(@elevenlabs, &(&1 != ctx.id))

      cases = [
        :missing_model,
        {["model"], sibling},
        {["audio", "input", "format", "type"], "audio/pcmu"},
        {["audio", "input", "format", "rate"], 16_000},
        {["audio", "input", "transcription"], nil},
        {["output_modalities"], ["text"]},
        {["audio", "output", "format", "type"], "audio/pcmu"},
        {["audio", "input", "turn_detection", "type"], "server_vad"},
        {["audio", "input", "turn_detection", "create_response"], false},
        {["audio", "input", "turn_detection", "interrupt_response"], true}
      ]

      for change <- cases do
        assert {:ok, prepared, settings} = prepare(ctx)

        assert {:ok, {session, public}, private} =
                 SpeechToSpeechRuntime.provider(prepared, settings, @activation)

        fixture = TestCallStartup.sts_transport(private, transport_options(ctx))
        tree = start_supervised!({CapabilityTree, owner: self()}, id: make_ref())

        assert {:ok, allocation, :starting} =
                 Session.start(CapabilityTree.scope(tree),
                   provider: session,
                   options: public,
                   private: fixture
                 )

        assert_receive {:realtime_request, setup}, 1_000
        assert setup["model"] == ctx.id
        assert_receive {:realtime_wire, wire}, 1_000
        monitor = Process.monitor(wire)

        changed =
          case change do
            :missing_model -> Map.delete(setup, "model")
            {path, value} -> put_in(setup, path, value)
          end

        RealtimeWire.deliver(wire, %{"type" => "session.created", "session" => changed})
        assert_receive {:vxpipe_speech_closed, ^allocation, _}, 1_000
        assert_receive {:DOWN, ^monitor, :process, ^wire, _}, 1_000
        refute_received {:vxpipe_speech, %{session: ^allocation, kind: :ready}}
        refute_received {:realtime_request, _}
        refute_received {:realtime_wire, _}
      end
    end
  end

  for {model, backend} <- @openai do
    @tag :gpt_handshake
    @tag id: model, backend: backend, host: "openai", session: GPTLiveSession
    test "#{model} accepts exact or missing optional echoes and rejects values from a sibling",
         ctx do
      sibling = if ctx.id == "gpt-live-1", do: "gpt-live-1.2", else: "gpt-live-1"

      for {options, backend} <- [
            {%{}, ctx.backend},
            {%{"backend_model" => "gpt-custom.3"}, "gpt-custom.3"}
          ],
          echo <- [:exact, :omitted, :model, :voice, :backend] do
        assert {:ok, prepared, settings} = prepare(ctx, options: options)

        assert {:ok, {session, public}, private} =
                 SpeechToSpeechRuntime.provider(prepared, settings, @activation)

        fixture =
          TestCallStartup.sts_transport(private,
            wire_module: TestGPTLiveTransport,
            wire_options: [observer: self()]
          )

        tree = start_supervised!({CapabilityTree, owner: self()}, id: make_ref())

        assert {:ok, allocation, :starting} =
                 Session.start(CapabilityTree.scope(tree),
                   provider: session,
                   options: public,
                   private: fixture
                 )

        {wire, setup} = gpt_setup(ctx.id, backend)
        provider = Session.provider(allocation)
        monitor = Process.monitor(provider)
        refute_received {:vxpipe_speech, %{session: ^allocation, kind: :ready}}

        response =
          case echo do
            :exact -> setup
            :omitted -> %{}
            :model -> Map.put(setup, "model", sibling)
            :voice -> put_in(setup, ["audio", "output", "voice"], "alloy")
            :backend -> put_in(setup, ["delegation", "responses", "model"], "gpt-other")
          end

        gpt_started(wire, response)

        if echo in [:omitted, :exact] do
          assert_receive {:vxpipe_speech, %{session: ^allocation, kind: :ready} = ready}, 1_000
          assert :ok = Session.ack(allocation, ready)
          assert :ok = Session.push_audio(allocation, <<1, 0>>, response_context: make_ref())

          assert_receive {:test_gpt_live_control, ^wire,
                          %{"type" => "session.input_audio.append", "audio" => "AQA="}},
                         1_000

          TestGPTLiveTransport.deliver_sync(wire, %{
            "type" => "session.closed",
            "reason" => "remote_hangup"
          })

          assert_receive {:DOWN, ^monitor, :process, ^provider, :normal}, 1_000
        else
          assert_receive {:DOWN, ^monitor, :process, ^provider, {:shutdown, :model_mismatch}},
                         1_000

          refute_received {:vxpipe_speech, %{session: ^allocation, kind: :ready}}
        end

        assert :ok = Session.close(allocation)
        refute_received {:test_gpt_live_started, _, _}
      end
    end
  end

  defp gpt_setup(id, backend) do
    assert_receive {:test_gpt_live_started, wire, _connection}, 1_000

    assert_receive {:test_gpt_live_control, ^wire,
                    %{"type" => "session.start", "session" => setup}},
                   1_000

    assert setup["instructions"] == "private-prompt"
    assert setup["model"] == id
    assert setup["audio"]["format"] == %{"type" => "audio/pcm", "rate" => 24_000}
    assert setup["audio"]["output"]["voice"] == "marin"
    assert setup["delegation"]["responses"]["model"] == backend
    assert [%{"name" => "echo"}] = setup["delegation"]["responses"]["tools"]
    {wire, Map.take(setup, ["model", "audio", "delegation"])}
  end

  defp gpt_started(wire, echo) do
    TestGPTLiveTransport.deliver_sync(wire, %{
      "type" => "session.started",
      "session" => Map.put(echo, "id", "test-session")
    })
  end

  defp fish_live_setup(allocation) do
    assert_receive {:live_wire, wire}, 1_000
    monitor = Process.monitor(wire)
    assert_receive {:live_sent, ^wire, %{"type" => "session.start"} = start}, 1_000
    assert start["language"] == "en"
    assert start["voice"]["reference_id"] == "1c8ce946e6c847e6a3b32a88cce2a1e4"

    assert start["audio"] == %{
             "encoding" => "pcm_s16le",
             "sample_rate" => 16_000,
             "output_sample_rate" => 24_000
           }

    refute Map.has_key?(start, "instructions")
    refute Map.has_key?(start, "tools")
    refute inspect(start) =~ "private-prompt"
    refute_received {:vxpipe_speech, %{session: ^allocation, kind: :ready}}

    assert {:error, :not_ready} =
             Session.push_audio(allocation, <<0, 0>>, response_context: make_ref())

    {wire, monitor}
  end

  defp fish_realtime_setup(ctx, allocation) do
    assert_receive {:realtime_wire, wire}, 1_000
    monitor = Process.monitor(wire)

    RealtimeWire.deliver(wire, %{
      "type" => "session.created",
      "session" => %{"id" => "initial", "model" => ctx.id, "type" => "realtime", "audio" => %{}}
    })

    assert_receive {:realtime_sent, ^wire, %{"type" => "session.update", "session" => setup}},
                   1_000

    assert setup["instructions"] == expected_prompt(ctx)
    assert [%{"name" => "echo"}] = setup["tools"]
    assert setup["audio"]["output"]["voice"] == "2321552f1b0d4120b89e59a108bfa9d7"
    assert setup["audio"]["input"]["format"]["rate"] == 16_000
    assert setup["audio"]["output"]["format"]["rate"] == 24_000
    refute_received {:vxpipe_speech, %{session: ^allocation, kind: :ready}}

    assert {:error, :not_ready} =
             Session.push_audio(allocation, <<0, 0>>, response_context: make_ref())

    {wire, monitor, setup}
  end

  defp expected_prompt(%{provider: provider}) when provider in [:elevenlabs, :fish_audio],
    do: RealtimeOpening.session_instructions("private-prompt", "Welcome")

  defp expected_prompt(_), do: "private-prompt"

  defp transport_options(%{provider: :elevenlabs}) do
    observer = self()

    plug = fn conn ->
      assert conn.method == "POST"
      assert conn.request_path == "/v1/convai/realtime/client_secrets"
      assert Plug.Conn.get_req_header(conn, "xi-api-key") == ["same-test-value"]
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(observer, {:realtime_request, JSON.decode!(body)["session"]})

      Req.Test.json(conn, %{
        "value" => "synthetic-ephemeral",
        "expires_at" => System.os_time(:second) + 60
      })
    end

    [wire_module: RealtimeWire, wire_options: [observer: self()], api_options: [plug: plug]]
  end

  defp transport_options(ctx), do: [wire_module: ctx.transport, wire_options: [observer: self()]]

  defp acknowledge(%{session: FishAudio.LiveSession}, allocation) do
    {wire, monitor} = fish_live_setup(allocation)
    LiveWire.ready(wire)
    {wire, monitor}
  end

  defp acknowledge(%{session: FishAudio.RealtimeSession} = ctx, allocation) do
    {wire, monitor, setup} = fish_realtime_setup(ctx, allocation)
    RealtimeWire.deliver(wire, %{"type" => "session.updated", "session" => setup})
    {wire, monitor}
  end

  defp acknowledge(%{provider: :elevenlabs} = ctx, allocation) do
    assert_receive {:realtime_request, setup}, 1_000
    assert setup["model"] == ctx.id
    assert setup["instructions"] == expected_prompt(ctx)
    assert [%{"name" => "echo"}] = setup["tools"]
    assert setup["audio"]["output"]["voice"] == "brian"
    assert setup["audio"]["input"]["format"] == %{"type" => "audio/pcm", "rate" => 24_000}
    assert setup["audio"]["input"]["transcription"] == %{}

    assert setup["audio"]["input"]["turn_detection"] == %{
             "type" => "semantic_vad",
             "create_response" => true,
             "interrupt_response" => false
           }

    assert_receive {:realtime_wire, wire}, 1_000
    monitor = Process.monitor(wire)
    refute_received {:vxpipe_speech, %{session: ^allocation, kind: :ready}}
    RealtimeWire.deliver(wire, %{"type" => "session.created", "session" => setup})
    {wire, monitor}
  end

  defp acknowledge(%{session: GPTLiveSession} = ctx, allocation) do
    {_, backend} = List.keyfind(@openai, ctx.id, 0)
    {wire, setup} = gpt_setup(ctx.id, backend)
    monitor = Process.monitor(wire)
    refute_received {:vxpipe_speech, %{session: ^allocation, kind: :ready}}
    gpt_started(wire, setup)
    {wire, monitor}
  end

  defp acknowledge(%{provider: :google} = ctx, allocation) do
    assert_receive {:test_google_sts_started, wire, _}, 1_000
    monitor = Process.monitor(wire)
    assert_receive {:test_google_sts_control, ^wire, encoded}, 1_000
    refute_received {:vxpipe_speech, %{session: ^allocation, kind: :ready}}
    setup = JSON.decode!(encoded)

    acknowledgement =
      if ctx.session == DuplexSession do
        assert setup["event_type"] == "interaction.create" and setup["model"] == ctx.id
        %{"event_type" => "interaction.created", "interaction_id" => "test-session"}
      else
        assert setup["setup"]["model"] == "models/" <> ctx.id
        assert setup["setup"]["inputAudioTranscription"] == %{}
        assert setup["setup"]["outputAudioTranscription"] == %{}
        %{"setupComplete" => %{}}
      end

    TestGoogleSTSTransport.deliver_sync(wire, JSON.encode!(acknowledgement))
    {wire, monitor}
  end

  test "direct runtime options reject crossed recognition and synthesis adapters without raising" do
    alias Vxpipe.CallEngine.SpeechRuntimeOptions

    for other <- [Vxpipe.Providers.Deepgram.STTSession, TTSSession] do
      assert {:error, :invalid_speech_runtime_options} =
               SpeechRuntimeOptions.resolve([], other, @kind)
    end

    for session <- [STSSession, DuplexSession, GPTLiveSession] do
      assert {:ok, []} = SpeechRuntimeOptions.resolve([], session, @kind)
    end
  end

  test "a synthesis descriptor cannot be identified as a two-way provider" do
    assert {:ok, _} = TTSSession.configure([])
    assert {:error, _} = SpeechToSpeechRuntime.configure(TTSSession, [])
    assert {:error, _} = SpeechToSpeechRuntime.usage_identity(TTSSession, [])
    assert {:error, _} = SpeechToSpeechRuntime.provider({TTSSession, []}, [])
  end

  defp prepare(ctx, flags \\ []) do
    tenant = Keyword.get(flags, :tenant, "one")

    assert {:ok, selection} =
             CapabilitySelection.new(
               %{provider: ctx.host, model: ctx.id, options: Keyword.get(flags, :options, %{})},
               @kind,
               []
             )

    credential = %ProviderCredential{
      id: "shared",
      tenant_id: tenant,
      provider: ctx.host,
      name: "default",
      version: Keyword.get(flags, :version, 1),
      auth_kind: "api_key",
      owner: :platform,
      payload: %{"api_key" => "same-test-value"}
    }

    credential = struct!(credential, Keyword.get(flags, :credential, []))
    saved = if flags[:missing], do: %{}, else: %{{tenant, ctx.host, "default"} => credential}

    options = [
      credential_source: {TestTenantCredentialSource, {self(), saved}},
      credential_bindings: flags[:pins],
      speech_to_speech: [providers: %{ctx.session => Keyword.get(flags, :overrides, [])}]
    ]

    SpeechProviderResolution.resolve_provider(selection, tenant, options, @kind)
  end
end
