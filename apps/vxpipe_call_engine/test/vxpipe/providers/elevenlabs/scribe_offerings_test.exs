defmodule Vxpipe.Providers.ElevenLabs.ScribeOfferingsTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.PlanStartup.SpeechProviderResolution

  alias Vxpipe.CallEngine.Speech.{
    CapabilityTree,
    ConversationLanguages,
    Models,
    Offering,
    Offerings,
    Session
  }

  alias Vxpipe.CallEngine.{SpeechToTextRuntime, TestTenantCredentialSource}
  alias Vxpipe.CallEngine.TestElevenLabsScribeTransport, as: Wire
  alias Vxpipe.Providers.ElevenLabs.{Scribe, STTSession}

  @v2 "scribe_v2_realtime"
  @v3 "scribe_v3_live"

  test "the catalog, alias validation and call preferences resolve against each variant" do
    assert {:ok, [v2, v3]} = Offerings.installed(:stt, "elevenlabs")
    assert v2.id == @v2 and v2.default
    assert v3.id == @v3 and not v3.default
    assert v2.model == Models.Scribe and v3.model == Models.Scribe
    assert v2.variant != v3.variant
    assert {:error, _} = Offerings.resolve(:stt, "elevenlabs", @v2 <> "_other")
    prefs = ["cmn-Hans", "es-MX", "en"]

    for order <- [[v2, v3], [v3, v2]] do
      resolved =
        Task.async_stream(
          order,
          fn offer ->
            {offer.id, ConversationLanguages.resolve(prefs, :stt, "elevenlabs", offer.id)}
          end,
          timeout: 5000
        )

      assert Enum.to_list(resolved) == Enum.map(order, &{:ok, {&1.id, ~w(zh es en)}})
    end

    for offer <- [v2, v3] do
      refute "eng" in Offering.languages(offer).values
      assert {:ok, _} = select(offer.id, false, ~w(eng spa))
      assert {:error, _} = select(offer.id, false, ~w(eng eng))
      assert {:error, _} = select(offer.id, true, ~w(zz))
      assert {:error, _} = Scribe.public_options(model: offer.id, secondary_languages: ["fr"])
      assert {:ok, _} = Scribe.public_options(model: offer.id, language_code: "zz")
    end
  end

  for {model, variant, protocol} <- [
        {Models.Scribe, :realtime_v2, Vxpipe.Providers.Soniox.STT},
        {Models.SonioxSTT, :v6, Scribe}
      ] do
    test "#{inspect(model)} rejects #{inspect(protocol)} input even with all commands disabled" do
      entry =
        Offering.entry(@v2, unquote(model), unquote(variant), true, vad: false, controls: [])

      assert {:error, :invalid_offering} =
               Offering.direct(:stt, :elevenlabs, unquote(protocol), [entry])
    end
  end

  test "a restricted offering cannot restore hints through a saved language_code or an alias" do
    assert {:ok, offer} = Offerings.resolve(:stt, "elevenlabs", @v2)

    assert {:ok, limited} =
             Vxpipe.CallEngine.Speech.Recognition.narrow(offer.rules, languages: ["en"])

    narrowed = %{offer | rules: limited}
    assert {:ok, english} = select(@v2, false, ["en"])
    assert {:ok, _} = Offering.selection_options(narrowed, english)
    assert {:error, _} = Offering.selection_options(narrowed, %{english | languages: ["spa"]})

    assert {:error, _} =
             Offering.selection_options(narrowed, %{
               english
               | languages: [],
                 options: %{"language_code" => "fr"}
             })

    assert {:error, _} =
             Offering.selection_options(offer, %{english | options: %{"language_code" => "fr"}})
  end

  for {id, sibling} <- [{@v2, @v3}, {@v3, @v2}], strategy <- [:manual, :vad] do
    test "#{id} #{strategy} validates echo and requires a primary before secondaries" do
      id = unquote(id)
      strategy = unquote(strategy)
      assert {:ok, offer} = Offerings.resolve(:stt, "elevenlabs", id)

      options = [
        model: id,
        commit_strategy: strategy,
        language_code: "eng",
        secondary_languages: ["fr", "es"]
      ]

      assert {:ok, descriptor} = offer.session.configure(options)
      continuous = unquote(strategy == :vad)

      assert descriptor.endpointing ==
               unquote(if(strategy == :vad, do: :provider_gap, else: :local_gap))

      assert descriptor.frame_input? == continuous
      assert descriptor.turn_finalize? == continuous
      assert {:ok, config} = Scribe.new([api_key: "test"] ++ options)

      pairs =
        config
        |> Scribe.connection_options()
        |> Map.fetch!(:url)
        |> URI.parse()
        |> Map.fetch!(:query)
        |> URI.query_decoder()
        |> Enum.to_list()

      assert {"model_id", id} in pairs
      assert {"audio_format", "pcm_16000"} in pairs
      assert {"language_code", "eng"} in pairs
      assert {"commit_strategy", Atom.to_string(strategy)} in pairs
      assert for({"secondary_languages", language} <- pairs, do: language) == ["fr", "es"]

      assert {:error, :invalid_message} =
               Scribe.decode_with_profile(ack(unquote(sibling)), strategy, id)

      assert {:ok, {:ready, "test", profile}} = Scribe.decode_with_profile(ack(id), strategy, id)
      assert profile.acknowledged == %{"model_id" => id}
      assert "audio_format" in profile.missing
      assert "sample_rate" in profile.missing
      assert "commit_strategy" in profile.missing
    end
  end

  for id <- [@v2, @v3], vad <- [false, true] do
    test "#{id} with engine VAD #{vad} binds continuous recognition to this attempt" do
      id = unquote(id)
      assert {:ok, selection} = select(id, unquote(vad), ~w(eng es fr))
      entries = %{{"one", "elevenlabs", "default"} => %{"api_key" => "offline"}}

      wire = [
        wire_module: Wire,
        wire_options: [observer: self()],
        activity_options: [local: true]
      ]

      options = [
        credential_source: {TestTenantCredentialSource, {self(), entries}},
        speech_to_text: [providers: %{STTSession => wire}]
      ]

      assert {:ok, prepared, settings} =
               SpeechProviderResolution.resolve_provider(
                 selection,
                 "one",
                 options,
                 :speech_to_text
               )

      assert {:ok, {STTSession, public}, private} =
               SpeechToTextRuntime.provider(prepared, settings)

      assert public[:commit_strategy] == :vad
      assert public[:language_code] == "eng" and public[:secondary_languages] == ["es", "fr"]
      assert private[:activity_options] == [local: true]
      assert Keyword.has_key?(private, :speech_binding)

      assert {:error, _} =
               SpeechToTextRuntime.provider(
                 prepared,
                 Keyword.put(settings, :activity_options, [])
               )

      refute_received {:scribe_started, _}
      tree = start_supervised!({CapabilityTree, owner: self()})

      assert {:ok, session, :starting} =
               Session.start(CapabilityTree.scope(tree),
                 provider: STTSession,
                 options: public,
                 private: private
               )

      assert_receive {:scribe_started, peer}, 1000
      Wire.deliver_frame(peer, ack(id))
      assert_receive {:vxpipe_speech, %{session: ^session, kind: :ready} = ready}, 1000
      assert :ok = Session.ack(session, ready)
      assert {:ok, descriptor} = Session.describe(session)
      assert descriptor.usage_identity.model == id
      assert descriptor.endpointing == :provider_gap
      assert :ok = Session.push_audio(session, <<1, 0>>)
      assert_receive {:scribe_audio, ^peer, <<1, 0>>}
      assert :ok = Session.close(session)
    end
  end

  defp select(id, vad, languages),
    do:
      CapabilitySelection.new(
        %{provider: "elevenlabs", model: id, vad: vad, languages: languages},
        :speech_to_text,
        []
      )

  defp ack(id),
    do:
      JSON.encode!(%{
        message_type: "session_started",
        session_id: "test",
        config: %{model_id: id}
      })
end
