defmodule Vxpipe.CallEngine.Speech.SynthesisBindingTest do
  use ExUnit.Case, async: true
  @moduletag :capture_log

  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.PlanStartup.SpeechProviderResolution
  alias Vxpipe.CallEngine.Speech.{Audio, CapabilityTree, Event, Session, TTSUsage}

  alias Vxpipe.CallEngine.{
    ProviderCredential,
    RoomRegistry,
    TestRequestTTS,
    TestTenantCredentialSource,
    TextToSpeechRuntime
  }

  alias Vxpipe.Providers.{FishAudio, Google, Sarvam, Zenmux}

  @hosts [
    {:google, "gemini-3.1-flash-tts-preview", Google.TTSSession, Google.TTSRequest,
     Zenmux.TTSRequest},
    {:zenmux, "google/gemini-3.1-flash-tts-preview", Zenmux.TTSSession, Zenmux.TTSRequest,
     Google.TTSRequest}
  ]

  setup do
    tree = start_supervised!({CapabilityTree, owner: self()})
    key = "test-#{System.unique_integer([:positive])}"
    {:ok, _} = Registry.register(RoomRegistry, {__MODULE__, key}, nil)
    {:ok, scope: CapabilityTree.scope(tree), key: key}
  end

  for {host, model, session, driver, wrong} <- @hosts do
    describe "#{host} requests" do
      @describetag provider: host, model: model, session: session, driver: driver, wrong: wrong

      test "private handoff pins the host, credential version and exact request driver", ctx do
        assert {:ok, {session, config} = selected, settings} = prepare(ctx, [])
        assert session == ctx.session
        assert settings[:request_module] == ctx.driver
        assert config.api_key == ctx.key

        assert {:ok, {^session, public}, private, descriptor} =
                 TextToSpeechRuntime.provider(selected, settings)

        assert public[:model] == ctx.model
        assert descriptor.usage_identity.provider == ctx.provider
        assert descriptor.usage_identity.model == ctx.model
        assert descriptor.usage_identity.provenance == :locally_measured
        assert private[:request_module] == ctx.driver
        refute inspect({public, private, settings, descriptor}) =~ ctx.key

        assert {:ok, {^session, other}, _} = prepare(ctx, [], "tenant", 2)
        assert {:ok, {^session, foreign}, _} = prepare(ctx, [], "other", 1)

        for replacement <- [other, foreign, %{config | api_key: "other"}] do
          assert {:error, _} = TextToSpeechRuntime.provider({session, replacement}, settings)
        end

        for changes <- [
              [request_module: __MODULE__],
              [request_module: ctx.wrong],
              [credential_identity: %{}],
              [credential_identity: Map.put(settings[:credential_identity], "version", 1.0)],
              [speech_binding: nil],
              [wire_options: []]
            ] do
          assert {:error, _} =
                   TextToSpeechRuntime.provider(selected, Keyword.merge(settings, changes))
        end
      end

      test "recognition cannot prepare a synthesis config", ctx do
        assert {:ok, selected, settings} = prepare(ctx, [])
        assert {:error, _} = Vxpipe.CallEngine.SpeechToTextRuntime.provider(selected, settings)
        {session, config} = selected
        assert {:error, _} = Vxpipe.CallEngine.SpeechToTextRuntime.usage_identity(session, config)
      end

      test "public synthesis options alone cannot allocate a hosted session or report recognition",
           ctx do
        {public, _} = runtime(ctx)
        assert {:error, _} = TextToSpeechRuntime.provider({ctx.session, public}, [])

        assert {:error, _} =
                 Vxpipe.CallEngine.SpeechToTextRuntime.usage_identity(ctx.session, public)
      end

      test "a low-level session rechecks the driver even without a prepared binding", ctx do
        assert {:ok, {session, bound}, _} = prepare(ctx, [])
        protocol = bound.__struct__
        assert {:ok, config} = protocol.new(api_key: ctx.key)

        assert {:ok, session_id, :starting} =
                 Session.start(ctx.scope,
                   provider: session,
                   options: protocol.settings(config),
                   private: [config: config, request_module: ctx.wrong]
                 )

        assert_receive {:vxpipe_speech_closed, ^session_id, :initialization_failed}, 1_000
      end

      test "a low-level request cannot silently ignore a socket override", ctx do
        assert {:ok, {session, bound}, _} = prepare(ctx, [])
        protocol = bound.__struct__
        assert {:ok, config} = protocol.new(api_key: ctx.key)

        assert {:ok, allocation, :starting} =
                 Session.start(ctx.scope,
                   provider: session,
                   options: protocol.settings(config),
                   private: [
                     config: config,
                     wire_module: Vxpipe.CallEngine.Speech.ContextTTSSocket
                   ]
                 )

        assert_receive {:vxpipe_speech_closed, ^allocation, :initialization_failed}, 1_000
        refute_received {:vxpipe_speech, %Event{session: ^allocation, kind: :ready}}
      end

      test "incompatible overrides fail before credential lookup", ctx do
        for bad <- [
              [request_module: ctx.wrong],
              [request_module: nil],
              [request_module: String],
              [wire_module: ctx.driver],
              [wire_options: []],
              [maximum_requests: 0],
              [request_module: __MODULE__, request_module: __MODULE__]
            ] do
          assert {:error, :unsupported_text_to_speech_configuration} = prepare(ctx, bad)
        end

        refute_received {:tenant_credential_resolved, _, _, _}
      end

      for change <- [:missing_proof, :different_driver, :unexpected_wire] do
        @tag change: change
        test "allocation rejects #{change} before readiness", ctx do
          {public, private} = runtime(ctx)

          tampered =
            case ctx.change do
              :missing_proof -> Keyword.delete(private, :speech_binding)
              :different_driver -> Keyword.put(private, :request_module, ctx.driver)
              :unexpected_wire -> Keyword.put(private, :wire_options, [])
            end

          assert {:ok, session, :starting} =
                   Session.start(ctx.scope,
                     provider: ctx.session,
                     options: public,
                     private: tampered
                   )

          assert_receive {:vxpipe_speech_closed, ^session, :initialization_failed}, 1_000
          refute_received {:vxpipe_speech, %Event{session: ^session, kind: :ready}}
        end
      end

      @tag :untimed_interruption
      test "partial playback does not turn an untimed sentence into a spoken transcript", ctx do
        {public, private} = runtime(ctx)

        assert {:ok, session, :starting} =
                 Session.start(ctx.scope,
                   provider: ctx.session,
                   options: public,
                   private: private,
                   usage: true
                 )

        event(session, :ready)
        assert {:ok, descriptor} = Session.describe(session)
        text = "One two."
        assert {:ok, %{ref: request}} = Session.speak(session, text)
        assert %Event{request_ref: ^request} = event(session, :input_submitted)
        assert_receive {:test_request_tts_started, worker, ^text}, 1_000
        monitor = Process.monitor(worker)
        samples = div(descriptor.format.sample_rate, 5)
        pcm = :binary.copy(<<1, 0>>, samples)
        send(worker, {:audio, pcm})

        assert_receive {:vxpipe_speech_audio,
                        %Audio{request_ref: ^request, payload: ^pcm} = audio},
                       1_000

        assert :ok = Session.validate_audio(session, audio)
        assert :ok = Session.ack_audio(session, audio)
        assert_receive {:test_request_tts_audio_consumed, ^worker, :ok}, 1_000
        assert {:ok, ticket} = Session.fence_output(session, request)
        assert {:error, :invalid_playback} = Session.cancel(session, ticket, 201)
        assert {:ok, playback} = Session.cancel(session, ticket, 100)
        assert playback.request_played_ms == 100
        assert_receive {:DOWN, ^monitor, :process, ^worker, _}, 1_000
        assert %Event{request_ref: ^request, usage: usage} = event(session, :cancelled)
        assert usage.usage_identity.provider == ctx.provider
        assert usage.usage_identity.model == ctx.model
        assert usage.generated_bytes == 2 * samples and usage.input_characters == 8
        refute_received {:vxpipe_tts_timing, ^session, ^request, _}

        assert :no_cut =
                 Vxpipe.CallEngine.Speech.PlaybackText.cut(nil, text, playback.request_played_ms)

        assert {:ok, ^playback} = Session.cancel(session, ticket, 100)
        refute_received {:vxpipe_speech, %Event{session: ^session, request_ref: ^request}}
        assert :ok = Session.close(session)
      end

      test "cancelling while awaiting credit retains generated usage and isolates the next request",
           ctx do
        {public, private} = runtime(ctx)

        assert {:ok, session, :starting} =
                 Session.start(ctx.scope,
                   provider: ctx.session,
                   options: public,
                   private: private,
                   usage: true
                 )

        assert %Event{readiness: :initialized} = event(session, :ready)
        assert {:ok, %{ref: first}} = Session.speak(session, "First")

        assert %TTSUsage{input_characters: 5, generated_bytes: 0, request_ref: ^first} =
                 event(session, :input_submitted).usage

        assert_receive {:test_request_tts_started, worker, "First"}, 1_000
        monitor = Process.monitor(worker)
        send(worker, {:audio, <<1, 0, 2, 0>>})
        assert_receive {:vxpipe_speech_audio, %Audio{request_ref: ^first} = pending}, 1_000
        assert pending.usage.generated_bytes == 4
        assert pending.usage.usage_identity.provider == ctx.provider
        assert pending.usage.usage_identity.model == ctx.model
        assert {:ok, ticket} = Session.fence_output(session, first)
        assert {:ok, %{request_played_ms: 0}} = Session.cancel(session, ticket, 0)
        assert_receive {:DOWN, ^monitor, :process, ^worker, _}, 1_000

        assert %TTSUsage{generation: :cancelled, generated_bytes: 4, request_ref: ^first} =
                 event(session, :cancelled).usage

        assert {:ok, %{ref: second} = handle} = Session.speak(session, "Second")
        assert second != first

        assert %TTSUsage{input_characters: 6, generated_bytes: 0, request_ref: ^second} =
                 event(session, :input_submitted).usage

        assert_receive {:test_request_tts_started, next, "Second"}, 1_000
        assert {:error, _} = Session.validate_audio(session, pending)
        send(next, {:audio, <<3, 0>>})

        assert_receive {:vxpipe_speech_audio,
                        %Audio{request_ref: ^second, payload: <<3, 0>>} = audio},
                       1_000

        assert :ok = Session.validate_audio(session, audio)
        assert :ok = Session.ack_audio(session, audio)
        assert_receive {:test_request_tts_audio_consumed, ^next, :ok}, 1_000
        send(next, :complete)

        assert %TTSUsage{generation: :completed, generated_bytes: 2, request_ref: ^second} =
                 event(session, :completed).usage

        refute_received {:vxpipe_tts_timing, ^session, _, _}
        assert :no_cut = Vxpipe.CallEngine.Speech.PlaybackText.cut(nil, "First", 1)
        assert :ok = Session.settle_output(session, handle, 1)
        assert :ok = Session.close(session)
      end
    end
  end

  test "a runtime default never crosses between a streamed recognizer and a synthesizer" do
    alias Vxpipe.CallEngine.SpeechRuntimeOptions

    assert {:error, :invalid_speech_runtime_options} =
             SpeechRuntimeOptions.resolve(
               [],
               Vxpipe.Providers.Deepgram.STTSession,
               :text_to_speech
             )

    assert {:error, :invalid_speech_runtime_options} =
             SpeechRuntimeOptions.resolve([], Google.TTSSession, :speech_to_text)
  end

  test "a recognition descriptor never supplies a synthesis usage identity" do
    alias Vxpipe.Providers.Soniox.STTSession
    assert {:ok, _} = STTSession.configure([])
    assert {:error, _} = TextToSpeechRuntime.usage_identity(STTSession, [])
    assert {:error, _} = TextToSpeechRuntime.provider({STTSession, []}, [])
  end

  def timing, do: :untimed_socket
  def accepts?(protocol), do: protocol in [Google.TTS, Zenmux.TTS]

  def run(config, text, consume) do
    [{pid, _}] = Registry.lookup(RoomRegistry, {__MODULE__, config.api_key})
    TestRequestTTS.run(%{config | endpoint: pid}, text, consume)
  end

  for {provider, model, session, wire} <- [
        {:fish_audio, "s2.1-pro", FishAudio.TTSSession, FishAudio.TTSSocket},
        {:sarvam, "bulbul:v4-flash", Sarvam.TTSSession, Sarvam.TTSSocket}
      ] do
    @tag provider: provider, model: model, session: session, wire: wire
    test "#{provider} pins its transport and credential before the socket opens", ctx do
      for invalid <- [
            [request_module: __MODULE__],
            [wire_module: Google.TTSRequest],
            [wire_options: :invalid]
          ] do
        assert {:error, :unsupported_text_to_speech_configuration} = prepare(ctx, invalid)
      end

      refute_received {:tenant_credential_resolved, _, _, _}
      assert {:ok, {session, config} = selected, settings} = prepare(ctx, [])
      assert settings[:wire_module] == ctx.wire

      assert {:ok, {^session, public}, private, descriptor} =
               TextToSpeechRuntime.provider(selected, settings)

      assert descriptor.usage_identity.provider == ctx.provider
      assert descriptor.usage_identity.model == ctx.model
      assert config.api_key == ctx.key
      refute inspect({public, private, settings, descriptor}) =~ ctx.key
      assert {:ok, {^session, other}, _} = prepare(ctx, [], "tenant", 2)
      assert {:ok, {^session, foreign}, _} = prepare(ctx, [], "other", 1)

      for replacement <- [other, foreign, %{config | api_key: "other"}] do
        assert {:error, _} = TextToSpeechRuntime.provider({session, replacement}, settings)
      end
    end

    # A close notification can precede release of the scope's admission slot.
    for change <- [:missing_proof, :different_wire, :unexpected_request] do
      @tag provider: provider, model: model, session: session, change: change
      test "#{provider} rejects #{change} before socket readiness", ctx do
        assert {:ok, selected, settings} = prepare(ctx, [])

        assert {:ok, {session, public}, private, _} =
                 TextToSpeechRuntime.provider(selected, settings)

        tampered =
          case ctx.change do
            :missing_proof -> Keyword.delete(private, :speech_binding)
            :different_wire -> Keyword.put(private, :wire_module, __MODULE__)
            :unexpected_request -> Keyword.put(private, :request_module, __MODULE__)
          end

        assert {:ok, id, :starting} =
                 Session.start(ctx.scope, provider: session, options: public, private: tampered)

        assert_receive {:vxpipe_speech_closed, ^id, :initialization_failed}, 1000
        refute_received {:vxpipe_speech, %Event{session: ^id, kind: :ready}}
      end
    end
  end

  test "a missing private Bulbul language cannot be replaced with a public default" do
    assert {:ok, config} = Sarvam.TTS.new(api_key: "fixture")
    bad = %{config | language: nil}
    assert {:error, :invalid_configuration} = Sarvam.TTSSession.request_configuration(bad)

    assert {:error, :invalid_configuration} =
             TextToSpeechRuntime.provider({Sarvam.TTSSession, bad}, [])
  end

  defp event(session, kind) do
    assert_receive {:vxpipe_speech, %Event{session: ^session, kind: ^kind} = event}, 1_000
    assert :ok = Session.ack(session, event)
    event
  end

  defp runtime(ctx) do
    assert {:ok, selected, settings} = prepare(ctx, request_module: __MODULE__)
    assert {:ok, {_, public}, private, _} = TextToSpeechRuntime.provider(selected, settings)
    {public, private}
  end

  defp prepare(ctx, overrides, tenant \\ "tenant", version \\ 1) do
    provider = Atom.to_string(ctx.provider)
    input = %{provider: provider, model: ctx.model}
    assert {:ok, selection} = CapabilitySelection.new(input, :text_to_speech, [])

    credential = %ProviderCredential{
      id: "shared",
      tenant_id: tenant,
      owner: :platform,
      provider: provider,
      name: "default",
      version: version,
      auth_kind: "api_key",
      payload: %{"api_key" => ctx.key}
    }

    bindings = %{{tenant, provider, "default"} => credential}

    options = [
      credential_source: {TestTenantCredentialSource, {self(), bindings}},
      text_to_speech: [providers: %{ctx.session => overrides}]
    ]

    SpeechProviderResolution.resolve_provider(selection, tenant, options, :text_to_speech)
  end
end
