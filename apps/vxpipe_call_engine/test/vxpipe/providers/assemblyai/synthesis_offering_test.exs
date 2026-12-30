defmodule Vxpipe.Providers.AssemblyAI.SynthesisOfferingTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.PlanStartup.SpeechProviderResolution

  alias Vxpipe.CallEngine.Speech.{
    CapabilityTree,
    ContextTTSSocket,
    Event,
    Models,
    Offering,
    Offerings,
    Session
  }

  alias Vxpipe.CallEngine.{
    TestSpeechWireServer,
    TestTenantCredentialSource,
    TestTextToSpeechTransport,
    TextToSpeechRuntime
  }

  alias Vxpipe.Providers.{AssemblyAI, Mistral}
  alias Vxpipe.Providers.AssemblyAI.{TTS, TTSSession, TTSSocket}

  @id "assemblyai-tts-1"
  @choices ~w(en es de it pt fr)
  @names ~w(english spanish german italian portuguese french)

  test "all six codes reach the region-specific socket and the default keeps an explicit nil in the descriptor" do
    assert {:ok, offer} = Offerings.resolve(:tts, "assemblyai", @id)
    assert offer.model == Models.AssemblyAITTS and offer.variant == :v1
    assert offer.rules.sample_rates == [16_000, 24_000]
    assert offer.rules.languages == @choices
    assert offer.rules.timing == :word
    assert Offering.hints(offer, ["zh-CN", "es-MX"]) == ["es"]
    assert {:ok, descriptor} = TTSSession.configure([])

    assert descriptor.settings == %{
             model: @id,
             voice: "aai-kyla",
             sample_rate: 16_000,
             language: nil
           }

    assert descriptor.readiness == :provider_acknowledged

    for {code, name} <- [{nil, nil} | Enum.zip(@choices, @names)],
        {region, rate} <- [{"eu", 24_000}, {"us", 16_000}] do
      payload = if region == "us", do: %{}, else: %{"region" => region}

      assert {:ok, {TTSSession, config} = selected, settings} =
               prepare(List.wrap(code), rate, payload)

      assert settings[:speech_binding].offer == offer
      assert settings[:wire_module] == TTSSocket

      assert {:ok, {TTSSession, public}, private, actual} =
               TextToSpeechRuntime.provider(selected, settings)

      assert config.language == code
      assert actual.settings.language == code and actual.format.sample_rate == rate
      assert private[:config] == config
      refute inspect({public, private, actual}) =~ "private-fixture"
      assert {:ok, endpoints} = AssemblyAI.endpoints(region)

      assert %{headers: [{"authorization", "private-fixture"}], url: url} =
               TTS.connection_options(config)

      assert TTS.connection_options(config).model == offer.upstream
      [host, query] = String.split(url, "?")
      assert host == endpoints.tts

      base = %{
        "model_id" => @id,
        "voice_id" => "aai-kyla",
        "sample_rate" => Integer.to_string(rate),
        "word_boundaries" => "true",
        "encoding" => "pcm_s16le"
      }

      assert URI.decode_query(query) == if(name, do: Map.put(base, "language", name), else: base)
    end
  end

  test "invalid choices and crossed wires fail before credentials" do
    for wire <- [ContextTTSSocket, Mistral.TTSSocket, nil] do
      assert {:error, _} = prepare([], 16_000, %{}, wire_module: wire)
    end

    assert {:error, _} = prepare(["zh"], 16_000, %{})
    assert {:error, _} = prepare([], 8_000, %{})
    refute_received {:tenant_credential_resolved, _, _, _}
    assert {:error, _} = prepare([], 16_000, %{"region" => "unknown"})
    assert_received {:tenant_credential_resolved, "tenant", "assemblyai", "default"}
  end

  test "an authenticated prepared session needs the provider acknowledgement before a phrase" do
    tree = start_supervised!({CapabilityTree, owner: self()})
    wire = [wire_module: TestTextToSpeechTransport, wire_options: [observer: self()]]
    assert {:ok, selected, settings} = prepare(["de"], 24_000, %{}, wire)

    assert {:ok, {TTSSession, public}, private, _} =
             TextToSpeechRuntime.provider(selected, settings)

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: TTSSession,
               options: public,
               private: private,
               usage: true
             )

    assert_receive {:test_tts_transport_started, pid, _}, 1000
    assert {:error, :busy} = TTSSession.speak(Session.provider(session), make_ref(), "Too soon")
    TestTextToSpeechTransport.deliver_control(pid, :ready)

    assert_receive {:vxpipe_speech,
                    %Event{kind: :ready, session: ^session, readiness: :provider_acknowledged} =
                      event},
                   1000

    assert :ok = Session.ack(session, event)
    assert {:ok, %{ref: request}} = Session.speak(session, "Guten Tag")
    assert_receive {:test_tts_control, ^pid, {:generate, _, payload}}, 1000
    assert JSON.decode!(payload) == %{"type" => "Generate", "text" => "Guten Tag"}
    assert_receive {:test_tts_control, ^pid, ~s({"type":"Flush"})}, 1000

    assert_receive {:vxpipe_speech,
                    %Event{kind: :input_submitted, request_ref: ^request} = submitted},
                   1000

    assert submitted.usage.usage_identity.provider == :assemblyai
    assert submitted.usage.usage_identity.model == @id
    assert :ok = Session.ack(session, submitted)
    assert :ok = Session.close(session)
  end

  for echo <- ["private-upstream", @id] do
    @tag echo: echo
    test "a translated upstream model compares its Begin echo against the selected name (#{echo})",
         %{echo: echo} do
      server = start_supervised!({TestSpeechWireServer, owner: self()})

      connection = %{
        url: TestSpeechWireServer.endpoint(server),
        headers: [],
        model: "private-upstream",
        sample_rate: 16_000
      }

      options = [owner: self(), connection: connection, transport_options: []]

      socket =
        start_supervised!(%{
          id: TTSSocket,
          start: {TTSSocket, :start_link, [options]},
          restart: :temporary
        })

      assert_receive {:speech_wire_connected, peer}, 1000

      send(
        peer,
        {:send,
         [
           {:text,
            JSON.encode!(%{
              type: "Begin",
              configuration: %{model: echo, sample_rate: 16_000, encoding: "pcm_s16le"}
            })}
         ]}
      )

      expected = if echo == connection.model, do: :ready, else: {:error, :provider_failure}
      assert_receive {:vxpipe_tts_transport, ^socket, {:control, ^expected}}, 1000
    end
  end

  defp prepare(languages, rate, auth, overrides \\ []) do
    input = %{
      provider: "assemblyai",
      model: @id,
      languages: languages,
      options: %{"sample_rate" => rate}
    }

    payload = Map.put(auth, "api_key", "private-fixture")

    source =
      {TestTenantCredentialSource, {self(), %{{"tenant", "assemblyai", "default"} => payload}}}

    options = [credential_source: source, text_to_speech: [providers: %{TTSSession => overrides}]]

    with {:ok, selection} <- CapabilitySelection.new(input, :text_to_speech, []),
         do:
           SpeechProviderResolution.resolve_provider(
             selection,
             "tenant",
             options,
             :text_to_speech
           )
  end
end
