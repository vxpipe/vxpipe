defmodule Vxpipe.CallEngine.Speech.ContextSynthesisTest do
  use ExUnit.Case, async: true
  @moduletag :capture_log

  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.PlanStartup.SpeechProviderResolution

  alias Vxpipe.CallEngine.Speech.{
    CapabilityTree,
    ContextTTSSocket,
    Event,
    Models,
    Offering,
    Offerings,
    Session,
    Synthesis
  }

  alias Vxpipe.CallEngine.{
    TestTenantCredentialSource,
    TestTextToSpeechTransport,
    TextToSpeechRuntime
  }

  alias Vxpipe.Providers.{AssemblyAI, Inworld, Soniox}

  @hosts [
    {"inworld", "inworld-tts-2", Models.InworldTTS, :v2, Inworld.TTS, Inworld.TTSSession, :word},
    {"soniox", "tts-rt-v2", Models.SonioxTTS, :v2, Soniox.TTS, Soniox.TTSSession, :character}
  ]

  for {host, model, family, variant, protocol, session, timing} <- @hosts do
    describe "#{host} #{model}" do
      @describetag host: host,
                   model: model,
                   family: family,
                   variant: variant,
                   protocol: protocol,
                   session: session,
                   timing: timing

      test "binds the shared variant and preserves timing, all supported rates and exact host identity",
           ctx do
        assert {:ok, offer} = Offerings.resolve(:tts, ctx.host, ctx.model)
        assert offer.model == ctx.family and offer.variant == ctx.variant
        assert offer.protocol == ctx.protocol and offer.session == ctx.session
        assert offer.rules.timing == ctx.timing
        assert offer.rules.sample_rates == [8_000, 16_000, 24_000, 48_000]
        profile = offer.protocol.speech_protocol()
        assert profile.transport == {:context, ContextTTSSocket}
        assert profile.readiness == :initialized
        assert Synthesis.protocol?(profile)
        refute Synthesis.compatible?(%{offer.rules | timing: :receipt}, profile)
        refute Synthesis.protocol?(Map.delete(profile, :auth))
        refute Synthesis.protocol?(%{profile | timing: :receipt})
        refute Synthesis.protocol?(%{profile | readiness: :provider_acknowledged})
        refute Synthesis.protocol?(%{profile | transport: {:context, AssemblyAI.TTSSocket}})
        refute Synthesis.protocol?(%{profile | interruption: :replace_socket})

        for rate <- offer.rules.sample_rates do
          assert {:ok, {session, config} = selected, settings} =
                   prepare(ctx, [], %{"sample_rate" => rate})

          assert session == ctx.session
          assert config.model == ctx.model and config.sample_rate == rate
          assert settings[:speech_binding].offer == offer
          assert settings[:wire_module] == ContextTTSSocket

          assert {:ok, {^session, public}, private, descriptor} =
                   TextToSpeechRuntime.provider(selected, settings)

          assert descriptor.format.sample_rate == rate
          assert descriptor.usage_identity.provider == offer.provider
          assert descriptor.usage_identity.model == offer.id
          refute inspect({public, private, descriptor, settings}) =~ "private-test-key"
          refute Keyword.has_key?(public, :api_key)
        end
      end

      test "rejects crossed or incomplete socket overrides before looking up credentials", ctx do
        for bad <- [
              [wire_module: AssemblyAI.TTSSocket],
              [wire_module: __MODULE__],
              [wire_options: :invalid],
              [wire_module: nil],
              [request_module: ctx.protocol],
              [maximum_requests: 0]
            ] do
          assert {:error, _} = prepare(ctx, bad)
          refute_received {:tenant_credential_resolved, _, _, _}
        end

        assert {:error, _} = prepare(ctx, [], %{"sample_rate" => 22_050})
        assert {:error, _} = prepare(ctx, [], %{"voice" => " "})
        refute_received {:tenant_credential_resolved, _, _, _}
      end

      test "a low-level session also rejects a socket missing its send and close operations",
           ctx do
        tree = start_supervised!({CapabilityTree, owner: self()})
        assert {:ok, config} = ctx.protocol.new(auth(ctx.host))

        assert {:ok, allocation, :starting} =
                 Session.start(CapabilityTree.scope(tree),
                   provider: ctx.session,
                   options: [],
                   private: [
                     config: config,
                     wire_module: __MODULE__,
                     wire_options: [observer: self()]
                   ]
                 )

        assert_receive {:vxpipe_speech_closed, ^allocation, :initialization_failed}, 1_000
        refute_received :wrong_socket_started
      end

      test "an unbound session never silently ignores a crossed request worker", ctx do
        tree = start_supervised!({CapabilityTree, owner: self()})
        assert {:ok, config} = ctx.protocol.new(auth(ctx.host))

        private = [
          config: config,
          request_module: __MODULE__,
          wire_module: TestTextToSpeechTransport,
          wire_options: [observer: self()]
        ]

        assert {:ok, allocation, :starting} =
                 Session.start(CapabilityTree.scope(tree),
                   provider: ctx.session,
                   options: [],
                   private: private
                 )

        assert_receive {:vxpipe_speech_closed, ^allocation, :initialization_failed}, 1_000
        refute_received {:test_tts_transport_started, _, _}
      end

      test "maintains one private socket binding through startup and close", ctx do
        tree = start_supervised!({CapabilityTree, owner: self()})
        override = [wire_module: TestTextToSpeechTransport, wire_options: [observer: self()]]
        assert {:ok, selected, settings} = prepare(ctx, override)

        assert {:ok, {provider, public}, private, _} =
                 TextToSpeechRuntime.provider(selected, settings)

        assert {:ok, other, _} = prepare(ctx, override)
        assert {:error, _} = TextToSpeechRuntime.provider(other, settings)

        assert {:error, _} =
                 TextToSpeechRuntime.provider(selected, Keyword.put(settings, :wire_options, []))

        assert {:ok, session, :starting} =
                 Session.start(CapabilityTree.scope(tree),
                   provider: provider,
                   options: public,
                   private: private
                 )

        assert_receive {:test_tts_transport_started, pid, connection}, 1000
        assert connection == ctx.protocol.connection_options(private[:config])

        assert_receive {:vxpipe_speech,
                        %Event{kind: :ready, session: ^session, readiness: :initialized} = event},
                       1000

        assert :ok = Session.ack(session, event)
        ref = Process.monitor(pid)
        owner = Session.provider(session)
        owner_ref = Process.monitor(owner)
        assert :ok = Session.close(session)
        assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1000
        assert_receive {:DOWN, ^owner_ref, :process, ^owner, _}, 1000
      end
    end
  end

  test "Inworld keeps automatic omission and sends word timing with an explicit locale" do
    assert {:ok, offer} = Offerings.resolve(:tts, "inworld", "inworld-tts-2")
    assert Offering.hints(offer, ["fil-PH", "es-MX", "es-ES"]) == ["es-MX"]
    assert Offering.hints(offer, []) == []
    assert {:error, _} = Inworld.TTS.public_options(language: "fil-PH")

    for language <- [nil, "es-MX"] do
      assert {:ok, config} = Inworld.TTS.new(api_key: "fixture", language: language)

      assert %{headers: [{"authorization", "Basic fixture"}]} =
               Inworld.TTS.connection_options(config)

      assert [open, text, close] = Inworld.TTS.open_utterance(config, "id", "Hola")

      expected = %{
        "timestampType" => "WORD",
        "timestampTransportStrategy" => "ASYNC",
        "modelId" => offer.upstream,
        "voiceId" => "Ashley",
        "audioConfig" => %{"audioEncoding" => "PCM", "sampleRateHertz" => 16_000}
      }

      expected = if language, do: Map.put(expected, "language", language), else: expected
      assert JSON.decode!(open) == %{"contextId" => "id", "create" => expected}
      assert JSON.decode!(text) == %{"contextId" => "id", "sendText" => %{"text" => "Hola"}}
      assert JSON.decode!(close) == %{"contextId" => "id", "closeContext" => %{}}
    end
  end

  test "Soniox never describes English for a corrupt private configuration that would send null" do
    assert {:ok, config} = Soniox.TTS.new(api_key: "fixture", region: "eu")
    bad = %{config | language: nil}
    assert {:error, :invalid_configuration} = Soniox.TTSSession.request_configuration(bad)

    assert {:error, :invalid_configuration} =
             TextToSpeechRuntime.provider({Soniox.TTSSession, bad}, [])
  end

  test "Soniox keeps the original script rules and the mandatory language on the shared variant" do
    assert {:ok, offer} = Offerings.resolve(:tts, "soniox", "tts-rt-v2")

    for {preferences, language} <- [
          {[], "en"},
          {["cmn-Hans"], "zh"},
          {["zh-HK", "de"], "de"},
          {["zh-Hant", "sr-Cyrl", "bs-Cyrl", "kk-Latn", "fr"], "fr"},
          {["sr-Latn"], "sr"},
          {["kk-Cyrl"], "kk"}
        ] do
      assert Offering.hints(offer, preferences) == [language]
    end

    assert {:error, _} = Soniox.TTS.public_options(language: nil)
    assert {:ok, %{language: "en", voice: "Adrian"}} = Soniox.TTS.public_options([])
    assert {:error, _} = Soniox.TTS.new(api_key: "fixture")
    assert {:ok, config} = Soniox.TTS.new(api_key: "fixture", region: "eu", language: "fr")
    assert {:ok, endpoints} = Soniox.endpoints("eu")

    assert Soniox.TTS.connection_options(config) == %{
             url: endpoints.tts,
             headers: [{"authorization", "Bearer fixture"}]
           }

    assert [first, second] = Soniox.TTS.open_utterance(config, "stream", "Bonjour")

    assert JSON.decode!(first) == %{
             "stream_id" => "stream",
             "model" => offer.upstream,
             "voice" => "Adrian",
             "sample_rate" => 16_000,
             "language" => "fr",
             "return_timestamps" => true,
             "audio_format" => "pcm_s16le"
           }

    assert JSON.decode!(second) == %{
             "stream_id" => "stream",
             "text" => "Bonjour",
             "text_end" => true
           }
  end

  def accepts?(_session), do: true

  def start_link(options) do
    send(options[:transport_options][:observer], :wrong_socket_started)
    {:error, :incomplete}
  end

  defp auth("soniox"), do: [api_key: "fixture", region: "eu"]
  defp auth("inworld"), do: [api_key: "fixture"]

  defp prepare(ctx, overrides, options \\ %{}) do
    input = %{provider: ctx.host, model: ctx.model, options: options}

    payload =
      auth(ctx.host)
      |> Map.new(fn {k, v} -> {Atom.to_string(k), v} end)
      |> Map.put("api_key", "private-test-key")

    source = {TestTenantCredentialSource, {self(), %{{"tenant", ctx.host, "default"} => payload}}}

    settings = [
      credential_source: source,
      text_to_speech: [providers: %{ctx.session => overrides}]
    ]

    with {:ok, selected} <- CapabilitySelection.new(input, :text_to_speech, []),
         do:
           SpeechProviderResolution.resolve_provider(
             selected,
             "tenant",
             settings,
             :text_to_speech
           )
  end
end
