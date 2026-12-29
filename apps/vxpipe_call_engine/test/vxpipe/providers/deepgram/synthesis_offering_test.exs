defmodule Vxpipe.Providers.Deepgram.SynthesisOfferingTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.PlanStartup.SpeechProviderResolution
  alias Vxpipe.CallEngine.Speech.{Models, Offering, Offerings, Synthesis}
  alias Vxpipe.CallEngine.{CapabilityCatalog, TestTenantCredentialSource, TextToSpeechRuntime}
  alias Vxpipe.Providers.Deepgram.{FluxTextToSpeech, TTSSession, TTSSocket}
  alias Vxpipe.Providers.Rime

  test "Flux is one catalog choice with provider acknowledgement and an interrupt receipt" do
    assert {:ok, offer} = Offerings.resolve(:tts, "deepgram", "flux")
    assert offer.model == Models.FluxTTS
    assert offer.rules.voice_default == "hannah"
    assert offer.rules.timing == :receipt
    assert Offering.languages(offer) == %{multiple: false, default: "en", values: ["en"]}
    assert Offering.hints(offer, ["en"]) == []
    profile = offer.protocol.speech_protocol()
    assert profile.transport == {:persistent, TTSSocket}
    assert profile.completion == :speech_completed
    assert profile.readiness == :provider_acknowledged
    assert profile.interruption == :interrupt
    refute Synthesis.protocol?(%{profile | timing: :estimated_word})
    refute Synthesis.protocol?(%{profile | transport: {:persistent, Rime.TTSSocket}})
    assert {:error, _} = Offerings.resolve(:tts, "deepgram", "flux-haley-en")
    assert {:error, _} = Offerings.resolve(:tts, "rime", "flux-haley-en")
  end

  test "reject an undeclared synthesis variant without raising" do
    bad = Offering.entry("flux", Models.FluxTTS, :missing, true)
    assert {:error, :invalid_offering} = Offering.direct(:tts, :deepgram, FluxTextToSpeech, [bad])
  end

  test "a named voice and an explicit wire model select the same protocol and usage" do
    for rate <- [8_000, 16_000, 24_000, 32_000, 44_100, 48_000] do
      assert {:ok, family} = selection("flux", %{voice: "haley", sample_rate: rate}, ["en"])

      assert {:ok, pinned} =
               selection("flux-haley-en", %{encoding: "linear16", sample_rate: rate})

      assert {:ok, public} = CapabilityCatalog.speech_options(family)
      assert {:ok, ^public} = CapabilityCatalog.speech_options(pinned)
      assert public == [model: "flux-haley-en", encoding: :linear16, sample_rate: rate]

      for choice <- [family, pinned] do
        assert {:ok, {TTSSession, config} = prepared, settings} = prepare(choice)

        assert {:ok, {TTSSession, ^public}, _, descriptor} =
                 TextToSpeechRuntime.provider(prepared, settings)

        assert descriptor.usage_identity == %{
                 provider: :deepgram,
                 model: "flux-haley-en",
                 provenance: :provider_reported
               }

        assert descriptor.settings.model == "flux-haley-en"
        assert descriptor.format.sample_rate == rate

        assert %{url: url, headers: [{"Authorization", "Token fixture"}]} =
                 FluxTextToSpeech.connection_options(config)

        assert URI.decode_query(URI.new!(url).query) == %{
                 "model" => "flux-haley-en",
                 "sample_rate" => Integer.to_string(rate),
                 "encoding" => "linear16"
               }
      end
    end
  end

  test "omitted rate and the raw constructor keep their separate released defaults" do
    assert {:ok, family} = selection("flux", %{voice: "hannah"})

    assert {:ok, [model: "flux-hannah-en", encoding: :linear16]} =
             CapabilityCatalog.speech_options(family)

    assert {:ok, %{model: "flux-haley-en", sample_rate: 16_000}} =
             FluxTextToSpeech.public_options([])

    assert {:error, _} = selection("flux", %{voice: "haley"}, ["fr"])
    assert {:error, _} = selection("flux", %{voice: "haley", encoding: "opus"})
    assert {:error, _} = selection("flux", %{voice: "haley", sample_rate: 22_050})
    assert {:error, _} = selection("flux-haley-en", %{})
    assert {:error, _} = selection("flux-haley-en", %{encoding: "linear16"}, ["en"])
    assert {:error, _} = selection("other", %{encoding: "linear16"})
  end

  test "an explicit wire name cannot bypass a host restriction to named voices" do
    entry = Offering.entry("flux", Models.FluxTTS, :english, true, named_only: true)
    assert {:ok, [restricted]} = Offering.direct(:tts, :deepgram, FluxTextToSpeech, [entry])
    assert {:ok, public} = selection("flux", %{voice: "unlisted"})
    assert {:ok, explicit} = selection("flux-unlisted-en", %{encoding: "linear16"})
    assert {:ok, listed} = selection("flux-haley-en", %{encoding: "linear16"})
    assert {:error, _} = Offering.selection_options(restricted, public)
    assert {:error, _} = Offering.selection_options(restricted, explicit)

    assert {:ok, [model: "flux-haley-en", encoding: :linear16]} =
             Offering.selection_options(restricted, listed)
  end

  test "a prepared voice is private to one selected wire model and credential" do
    assert {:ok, choice} = selection("flux", %{voice: "haley"})
    assert {:ok, {TTSSession, config} = selected, settings} = prepare(choice)
    assert settings[:speech_binding].offer.id == "flux"
    assert settings[:wire_module] == TTSSocket

    assert {:error, _} =
             TextToSpeechRuntime.provider(
               {TTSSession, %{config | model: "flux-hannah-en"}},
               settings
             )

    assert {:error, _} =
             TextToSpeechRuntime.provider(
               {TTSSession, %{config | api_key: "other"}},
               settings
             )

    assert {:error, _} =
             TextToSpeechRuntime.provider(
               selected,
               Keyword.put(settings, :wire_module, Rime.TTSSocket)
             )
  end

  test "reject a crossed wire before reading credentials for either released selection" do
    assert {:ok, public} = selection("flux", %{voice: "haley"})
    assert {:ok, pinned} = selection("flux-haley-en", %{encoding: "linear16"})

    for choice <- [public, pinned] do
      assert {:error, _} = prepare(choice, wire_module: Rime.TTSSocket)
      refute_received {:tenant_credential_resolved, _, _, _}
    end
  end

  test "the direct constructor cannot allocate a sibling socket" do
    config = FluxTextToSpeech.new!(api_key: "fixture")

    assert {:error, _} =
             TextToSpeechRuntime.provider({TTSSession, config}, wire_module: Rime.TTSSocket)
  end

  defp selection(model, options, languages \\ []) do
    input = %{provider: "deepgram", model: model, options: options, languages: languages}
    CapabilitySelection.new(input, :text_to_speech, [])
  end

  defp prepare(selection, overrides \\ []) do
    bindings = %{{"tenant", "deepgram", "default"} => %{"api_key" => "fixture"}}

    options = [
      credential_source: {TestTenantCredentialSource, {self(), bindings}},
      text_to_speech: [providers: %{TTSSession => overrides}]
    ]

    SpeechProviderResolution.resolve_provider(selection, "tenant", options, :text_to_speech)
  end
end
