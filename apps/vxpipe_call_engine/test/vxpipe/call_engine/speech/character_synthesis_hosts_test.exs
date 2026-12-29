defmodule Vxpipe.CallEngine.Speech.CharacterSynthesisHostsTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Flow.CapabilitySelection

  alias Vxpipe.CallEngine.Speech.{
    AlternateCharacters,
    Audio,
    CapabilityTree,
    Event,
    NativeBinding,
    Offering,
    Offerings,
    Session
  }

  alias Vxpipe.CallEngine.{
    RoomRegistry,
    TestSpeechWireServer,
    TestTenantCredentialSource,
    TextToSpeechRuntime
  }

  alias Vxpipe.Providers.Registry, as: Providers

  @cells [
    {"soniox", "tts-rt-v2"},
    {"elevenlabs", "eleven_flash_v2_5"},
    {"elevenlabs", "eleven_multilingual_v2"}
  ]

  test "an unregistered host restricts the model without changing the original" do
    refute Map.has_key?(Providers.catalog(), "letters")
    assert {:ok, direct} = Offerings.resolve(:tts, "soniox", "tts-rt-v2")
    offer = alternate(direct.id)
    assert direct.rules.sample_rates == [8_000, 16_000, 24_000, 48_000]
    assert offer.rules.sample_rates == [16_000]
    assert Offering.hints(direct, ["es", "fr"]) == ["es"]
    assert Offering.hints(offer, ["es", "fr"]) == ["fr"]
    assert {:error, _} = prepare(offer, %{languages: ["es"]})
    assert {:error, _} = prepare(offer, %{options: %{"sample_rate" => 24_000}})
    refute_received {:tenant_credential_resolved, _, _, _}
  end

  test "a low-level session starts the declared socket without a separate wire override" do
    offer = alternate("tts-rt-v2")
    server = start_supervised!({TestSpeechWireServer, owner: self()})
    endpoint = TestSpeechWireServer.endpoint(server)
    assert {:ok, _} = Registry.register(RoomRegistry, {AlternateCharacters, offer.id}, endpoint)
    tree = start_supervised!({CapabilityTree, owner: self()})

    settings = [
      model: offer.id,
      language: "en",
      voice: offer.rules.voice_default,
      sample_rate: 16_000
    ]

    assert {:ok, config} = AlternateCharacters.new([api_key: "fixture"] ++ settings)

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: AlternateCharacters,
               options: settings,
               usage: true,
               private: [config: config, wire_options: [observer: self()]]
             )

    assert_receive {:speech_wire_connected, peer}, 1000
    event(session, :ready)
    assert_receive {:live_tts_socket, socket}, 1000
    ref = Process.monitor(socket)
    speak(session, peer, "A", offer)
    assert :ok = Session.close(session)
    assert_receive {:DOWN, ^ref, :process, ^socket, _}, 1_000
  end

  for {host, model} <- @cells do
    @tag host: host, model: model
    test "#{model} synthesizes two utterances on a different authenticated character stream",
         ctx do
      assert {:ok, original} = Offerings.resolve(:tts, ctx.host, ctx.model)
      offer = alternate(ctx.model)
      assert original.model == offer.model and original.variant == offer.variant
      refute original.protocol == offer.protocol
      assert {:error, _} = Offerings.resolve(:tts, "letters", offer.id)
      server = start_supervised!({TestSpeechWireServer, owner: self()})
      endpoint = TestSpeechWireServer.endpoint(server)
      assert {:ok, _} = Registry.register(RoomRegistry, {AlternateCharacters, offer.id}, endpoint)
      tree = start_supervised!({CapabilityTree, owner: self()})
      assert {:ok, {AlternateCharacters, public}, private, descriptor} = prepare(offer)
      assert_received {:tenant_credential_resolved, "tenant", "letters", "default"}
      assert descriptor.usage_identity.provider == :letters
      assert descriptor.usage_identity.model == offer.id

      assert {:ok, session, :starting} =
               Session.start(CapabilityTree.scope(tree),
                 provider: AlternateCharacters,
                 options: public,
                 private: private,
                 usage: true
               )

      assert_receive {:live_tts_socket, _}, 1_000
      assert_receive {:speech_wire_connected, peer}, 1000
      assert_receive {:speech_wire_authorization, ["Letters offline-fixture"]}, 1000
      upstream = "alternate/" <> ctx.model
      assert_receive {:speech_wire_model, [^upstream]}, 1000
      event(session, :ready)
      assert speak(session, peer, "A", offer) != speak(session, peer, "B", offer)
      ref = Process.monitor(peer)
      assert :ok = Session.close(session)
      assert_receive {:DOWN, ^ref, :process, ^peer, _}, 1000
      assert {:ok, ^original} = Offerings.resolve(:tts, ctx.host, ctx.model)
    end
  end

  defp speak(session, peer, letter, offer) do
    assert {:ok, %{ref: request} = handle} = Session.speak(session, letter)
    assert_receive {:speech_wire_frame, ^peer, :text, payload}, 1000
    assert %{"id" => id, "say" => ^letter, "voice" => voice} = JSON.decode!(payload)
    assert voice == offer.rules.voice_default
    assert %Event{request_ref: ^request} = event(session, :input_submitted)
    send(peer, {:send, [text: JSON.encode!(%{id: id, letter: letter, pcm: "AQA="})]})
    assert_receive {:vxpipe_tts_timing, ^session, ^request, {:character, [{^letter, 0, 1}]}}, 1000

    assert_receive {:vxpipe_speech_audio,
                    %Audio{request_ref: ^request, payload: <<1, 0>>} = audio},
                   1000

    assert audio.usage.usage_identity.model == offer.id
    assert audio.usage.usage_identity.provider == :letters
    assert :ok = Session.ack_audio(session, audio)
    assert %Event{request_ref: ^request} = event(session, :completed)
    assert :ok = Session.settle_output(session, handle, 1)
    id
  end

  defp event(session, kind) do
    assert_receive {:vxpipe_speech, %Event{session: ^session, kind: ^kind} = event}, 1000
    assert :ok = Session.ack(session, event)
    event
  end

  defp alternate(id) do
    assert {:ok, offers} = AlternateCharacters.offerings()
    assert {:ok, offer} = Offerings.fetch(offers, :tts, "letters", "char-" <> id)
    offer
  end

  defp prepare(offer, overrides \\ %{}) do
    selection = %CapabilitySelection{
      provider: "letters",
      model: offer.id,
      kind: :text_to_speech,
      credential_name: "default",
      options:
        if(offer.rules.voice_required?, do: %{"voice" => offer.rules.voice_default}, else: %{}),
      provider_options: %{}
    }

    bindings = %{{"tenant", "letters", "default"} => %{"api_key" => "offline-fixture"}}
    source = {TestTenantCredentialSource, {self(), bindings}}

    with {:ok, selected, settings} <-
           NativeBinding.resolve(offer, Map.merge(selection, overrides), "tenant",
             text_to_speech: [
               providers: %{AlternateCharacters => [wire_options: [observer: self()]]}
             ],
             credential_source: source
           ),
         do: TextToSpeechRuntime.provider(selected, settings)
  end
end
