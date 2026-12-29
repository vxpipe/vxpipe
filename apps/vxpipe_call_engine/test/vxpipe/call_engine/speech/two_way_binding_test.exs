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
    TestTenantCredentialSource
  }

  alias Vxpipe.Providers.Google.{DuplexSession, STSSession, TTSSession}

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

  for {model, session} <- [
        {"gemini-live-1", STSSession},
        {"gemini-4-live", STSSession},
        {"gemini-3.8-live", STSSession},
        {"gemini-live-duplex-1", DuplexSession}
      ] do
    describe model do
      @describetag id: model, session: session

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
                 SpeechToSpeechRuntime.provider(prepared, settings, @activation)

        assert {:ok, descriptor} = session.configure(public)
        assert descriptor.response_start?
        assert descriptor.usage_identity.model == ctx.id
        assert descriptor.usage_identity.provider == :google
        assert NativeBinding.authorized?(session, descriptor, private)
        refute NativeBinding.authorized?(session, %{descriptor | response_start?: false}, private)
        final = private[:config]
        assert final.speech_ref == config.speech_ref
        assert final.system_prompt == "private-prompt"

        assert [%{"name" => "echo", "parametersJsonSchema" => %{"type" => "object"}}] =
                 final.tools

        assert :ok = offer.protocol.validate(final)
        altered = Keyword.put(settings, :speech_binding, private[:speech_binding])

        assert {:error, _} =
                 SpeechToSpeechRuntime.provider({session, final}, altered, @activation)

        if session == DuplexSession, do: assert(final.opening == @activation.opening)

        for value <- [public, descriptor, private, settings] do
          refute inspect(value) =~ "private-prompt"
          refute inspect(value) =~ "same-test-value"
        end

        assert {:ok, [name: "google", model: id]} =
                 SpeechToSpeechRuntime.usage_identity(session, public)

        assert id == ctx.id
      end

      test "activation refuses a substituted tenant, version, attempt, transport or prompt",
           ctx do
        assert {:ok, {session, config} = prepared, settings} = prepare(ctx)
        assert %NativeBinding{} = settings[:speech_binding]

        for {tenant, version} <- [{"two", 1}, {"one", 2}, {"one", 1}] do
          assert {:ok, {^session, other}, _} = prepare(ctx, tenant: tenant, version: version)

          assert {:error, :invalid_configuration} =
                   SpeechToSpeechRuntime.provider({session, other}, settings, @activation)
        end

        assert {:error, :invalid_configuration} =
                 SpeechToSpeechRuntime.provider(
                   {session, %{config | system_prompt: "other"}},
                   settings,
                   @activation
                 )

        for altered <- [
              [],
              Keyword.delete(settings, :speech_binding),
              Keyword.delete(settings, :credential_identity),
              Keyword.update!(settings, :credential_identity, &Map.put(&1, "version", 2)),
              Keyword.update!(settings, :credential_identity, &Map.put(&1, "version", 1.0)),
              Keyword.put(settings, :wire_module, TestGoogleSTSTransport),
              Keyword.put(settings, :transport, :other),
              Keyword.put(settings, :system_prompt, "overridden")
            ] do
          assert {:error, :invalid_configuration} =
                   SpeechToSpeechRuntime.provider(prepared, altered, @activation)
        end
      end

      test "no credential is resolved for a crossed transport and no unavailable pin can fall back",
           ctx do
        for overrides <- [
              [wire_module: TestGoogleSTSTransport],
              [api_key: "other"],
              [transport: nil]
            ] do
          assert {:error, :unsupported_speech_to_speech_configuration} =
                   prepare(ctx, overrides: overrides)
        end

        refute_received {:tenant_credential_resolved, _, _, _}

        for options <- [
              [pins: %{}],
              [pins: %{{"google", "default"} => %{"id" => "wrong"}}],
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
                 SpeechToSpeechRuntime.provider(prepared, settings, @activation)

        assert {:ok, descriptor} = session.configure(public)

        fixture =
          TestCallStartup.sts_transport(private,
            wire_module: TestGoogleSTSTransport,
            wire_options: [observer: self()]
          )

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

        assert_receive {:test_google_sts_started, wire, _}, 1_000
        monitor = Process.monitor(wire)
        assert_receive {:test_google_sts_control, ^wire, encoded}, 1_000
        refute_received {:vxpipe_speech, %{session: ^allocation, kind: :ready}}
        setup = JSON.decode!(encoded)

        acknowledgement =
          if session == DuplexSession do
            assert setup["event_type"] == "interaction.create" and setup["model"] == ctx.id
            %{"event_type" => "interaction.created", "interaction_id" => "test-session"}
          else
            assert setup["setup"]["model"] == "models/" <> ctx.id
            %{"setupComplete" => %{}}
          end

        TestGoogleSTSTransport.deliver_sync(wire, JSON.encode!(acknowledgement))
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
                 SpeechToSpeechRuntime.provider(prepared, settings, @activation)

        assert {:ok, descriptor} = session.configure(public)

        for bad <- [
              Keyword.delete(private, :speech_binding),
              Keyword.update!(private, :config, &%{&1 | system_prompt: "changed"}),
              [wire_module: TestGoogleSTSTransport, wire_options: [observer: self()]] ++ private
            ] do
          # A closed notification can precede release of the allocation slot.
          tree = start_supervised!({CapabilityTree, owner: self()}, id: make_ref())
          scope = CapabilityTree.scope(tree)
          refute NativeBinding.authorized?(session, descriptor, bad)

          assert {:ok, allocation, :starting} =
                   Session.start(scope, provider: session, options: public, private: bad)

          assert_receive {:vxpipe_speech_closed, ^allocation, :initialization_failed}, 1_000
          refute_received {:test_google_sts_started, _, _}
        end
      end
    end
  end

  test "direct runtime options reject crossed recognition and synthesis adapters without raising" do
    alias Vxpipe.CallEngine.SpeechRuntimeOptions

    for other <- [Vxpipe.Providers.Deepgram.STTSession, TTSSession] do
      assert {:error, :invalid_speech_runtime_options} =
               SpeechRuntimeOptions.resolve([], other, @kind)
    end

    for session <- [STSSession, DuplexSession] do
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
             CapabilitySelection.new(%{provider: "google", model: ctx.id}, @kind, [])

    credential = %ProviderCredential{
      id: "shared",
      tenant_id: tenant,
      provider: "google",
      name: "default",
      version: Keyword.get(flags, :version, 1),
      auth_kind: "api_key",
      owner: :platform,
      payload: %{"api_key" => "same-test-value"}
    }

    credential = struct!(credential, Keyword.get(flags, :credential, []))
    saved = if flags[:missing], do: %{}, else: %{{tenant, "google", "default"} => credential}

    options = [
      credential_source: {TestTenantCredentialSource, {self(), saved}},
      credential_bindings: flags[:pins],
      speech_to_speech: [providers: %{ctx.session => Keyword.get(flags, :overrides, [])}]
    ]

    SpeechProviderResolution.resolve_provider(selection, tenant, options, @kind)
  end
end
