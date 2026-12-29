defmodule Vxpipe.Providers.Cartesia.SonicOfferingsTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.PlanStartup.SpeechProviderResolution
  alias Vxpipe.CallEngine.Speech.{ConversationLanguages, Models, Offering, Offerings}
  alias Vxpipe.CallEngine.{TestTenantCredentialSource, TextToSpeechRuntime}
  alias Vxpipe.Providers.Cartesia.{TTS, TTSSession}

  @voice "db6b0ed5-d5d3-463d-ae85-518a07d3c2b4"
  @dated "sonic-3.6-2026-08-27"
  @cases [
    {"sonic-3", :v3, :language},
    {"sonic-3.5", :v3_5, :language},
    {"sonic-3.6", :v3_6, :locale},
    {@dated, :v3_6_2026_08_27, :locale}
  ]

  for {id, variant, encoding} <- @cases do
    @tag id: id, variant: variant, encoding: encoding
    test "#{id} binds an exact variant before opening a socket", ctx do
      assert {:ok, offer} = Offerings.resolve(:tts, "cartesia", ctx.id)
      assert offer.model == Models.Sonic
      assert offer.variant == ctx.variant
      assert offer.encoding == ctx.encoding
      assert offer.default == (ctx.id == "sonic-3.6")
      assert offer.rules.sample_rates == [8_000, 16_000, 24_000, 48_000]
      assert offer.rules.timing == :word
      assert {:ok, selected} = selection(ctx.id, [])
      assert {:error, _} = prepare(selected, wire_module: Vxpipe.Providers.Mistral.TTSSocket)
      refute_received {:tenant_credential_resolved, _, _, _}
      assert {:ok, {TTSSession, _}, settings} = prepare(selected)
      assert settings[:speech_binding].offer == offer
    end

    @tag id: id, encoding: encoding
    test "#{id} preserves the wire field, sample rate and usage ID", ctx do
      assert {:error, _} = TTS.public_options(model: ctx.id)
      assert {:error, _} = TTS.public_options(model: ctx.id, voice: "not-a-uuid")
      assert {:error, _} = TTS.public_options(model: ctx.id, voice: @voice, sample_rate: 44_100)
      expected = if ctx.encoding == :locale, do: ["en-US"], else: ["en"]
      assert ConversationLanguages.resolve(["en-US"], :tts, "cartesia", ctx.id) == expected

      languages =
        if ctx.encoding == :locale do
          [[], ["en"], ["en-US"]]
        else
          assert {:error, _} = selection(ctx.id, ["en-US"])
          [[], ["en"]]
        end

      for codes <- languages, rate <- [8_000, 16_000, 24_000, 48_000] do
        assert {:ok, selected} = selection(ctx.id, codes, rate)
        assert {:ok, {TTSSession, config} = prepared, settings} = prepare(selected)

        assert {:ok, {TTSSession, _}, _, descriptor} =
                 TextToSpeechRuntime.provider(prepared, settings)

        assert descriptor.format.sample_rate == rate
        assert descriptor.usage_identity.provider == :cartesia
        assert descriptor.usage_identity.model == ctx.id
        assert [payload] = TTS.open_utterance(config, "one", "Hello")
        body = JSON.decode!(payload)
        assert body["model_id"] == ctx.id
        assert body["add_timestamps"] == true
        assert body["voice"] == %{"id" => @voice}
        assert body["output_format"]["sample_rate"] == rate
        expected = for code <- codes, into: %{}, do: {Atom.to_string(ctx.encoding), code}
        assert Map.take(body, ["language", "locale"]) == expected
      end
    end
  end

  test "an explicit dated pin survives a different default and declaration order" do
    assert {:ok, installed} = TTSSession.offerings()
    changed = for offer <- Enum.reverse(installed), do: %{offer | default: offer.id == "sonic-3"}
    assert {:ok, chosen} = Offerings.fetch(changed, :tts, "cartesia", @dated)
    assert chosen.upstream == @dated
    assert {:ok, config} = TTS.new(model: chosen.id, voice: @voice, api_key: "fixture")
    assert [payload] = TTS.open_utterance(config, "two", "Hello")
    assert JSON.decode!(payload)["model_id"] == @dated
    assert {:error, _} = Offerings.resolve(:tts, "cartesia", "sonic-3.6-future")
    assert {:error, _} = selection("sonic-3.6-future", [])
  end

  test "only trusted, closed encodings may be declared, even when language is omitted" do
    host = %{capability: :tts, provider: :cartesia, protocols: [TTS], limits: []}
    entry = Offering.entry(@dated, Models.Sonic, :v3_6_2026_08_27, true, encoding: :locale)
    assert {:ok, [offer]} = Offering.new(host, [protocol: TTS, encoding: :language], [entry])
    assert offer.encoding == :locale

    for bad <- [nil, :automatic, "locale", [:locale]] do
      assert {:error, :invalid_offering} =
               Offering.new(host, [protocol: TTS, encoding: bad], [entry])

      assert {:error, :invalid_offering} =
               Offering.direct(:tts, :cartesia, TTS, [%{entry | settings: [encoding: bad]}])
    end

    assert {:error, :invalid_offering} =
             Offering.direct(:tts, :cartesia, TTS, [%{entry | settings: []}])

    assert {:error, _} = TTS.new(voice: @voice, api_key: "fixture", encoding: :locale)
    assert {:error, _} = selection(@dated, [], 16_000, %{"encoding" => "locale"})
  end

  defp selection(id, languages, rate \\ 16_000, extra \\ %{}) do
    options = Map.merge(%{"voice" => @voice, "sample_rate" => rate}, extra)
    input = %{provider: "cartesia", model: id, languages: languages, options: options}
    CapabilitySelection.new(input, :text_to_speech, [])
  end

  defp prepare(selection, overrides \\ []) do
    bindings = %{{"tenant", "cartesia", "default"} => %{"api_key" => "fixture"}}

    options = [
      credential_source: {TestTenantCredentialSource, {self(), bindings}},
      text_to_speech: [providers: %{TTSSession => overrides}]
    ]

    SpeechProviderResolution.resolve_provider(selection, "tenant", options, :text_to_speech)
  end
end
