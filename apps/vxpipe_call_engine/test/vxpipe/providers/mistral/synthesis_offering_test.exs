defmodule Vxpipe.Providers.Mistral.SynthesisOfferingTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.PlanStartup.SpeechProviderResolution

  alias Vxpipe.CallEngine.Speech.{
    ContextTTSSocket,
    ConversationLanguages,
    ModelLanguages,
    Models,
    Offering,
    Offerings,
    Synthesis
  }

  alias Vxpipe.CallEngine.{TestTenantCredentialSource, TextToSpeechRuntime}
  alias Vxpipe.Providers.AssemblyAI
  alias Vxpipe.Providers.Mistral.{TTS, TTSSession, TTSSocket}

  @id "voxtral-mini-tts-3-0"
  @languages ~w(ar ca de en es fr hi hu it ja ko nl no pl pt ro ru tr uk vi zh)

  test "the saved language describes the input text and is never a separate socket control" do
    assert %{default: "input_text", values: @languages} =
             ModelLanguages.descriptor(:tts, "mistral", @id)

    assert ConversationLanguages.resolve(["zz", "fr-CA"], :tts, "mistral", @id) == ["fr"]

    for languages <- [[] | Enum.map(@languages, &[&1])] do
      assert {:ok, selection} = selection(languages)
      assert selection.languages == languages
      assert {:ok, {TTSSession, config} = selected, settings} = prepare(selection)

      assert {:ok, {TTSSession, public}, _, descriptor} =
               TextToSpeechRuntime.provider(selected, settings)

      assert descriptor.settings == %{model: @id, sample_rate: 24_000, voice: "voice_447"}
      refute Keyword.has_key?(public, :language)

      assert %{headers: [{"authorization", "Bearer fixture"}], voice: "voice_447", url: url} =
               TTS.connection_options(config)

      assert URI.decode_query(URI.parse(url).query) == %{"model" => @id}
      assert [{:append, "ctx", append}, flush] = TTS.open_utterance(config, "ctx", "Bonjour")
      assert JSON.decode!(append) == %{"type" => "input_text.append", "text" => "Bonjour"}
      assert JSON.decode!(flush) == %{"type" => "input_text.flush"}
    end

    assert {:error, _} = TTS.public_options(language: "fr")
    assert {:error, _} = selection(["fr-CA"])
  end

  test "an acknowledged Voxtral socket replaces its connection on interruption without claiming word timings" do
    assert {:ok, offer} = Offerings.resolve(:tts, "mistral", @id)
    assert offer.model == Models.VoxtralTTS and offer.variant == :mini_3
    assert offer.rules.sample_rates == [24_000]
    assert offer.rules.timing == :untimed_socket
    assert Offering.hints(offer, ["fr-CA"]) == ["fr"]
    assert Offering.hints(offer, ["zu"]) == []
    profile = offer.protocol.speech_protocol()
    assert profile.transport == {:context, TTSSocket}
    assert profile.readiness == :provider_acknowledged
    assert profile.interruption == :replace_socket
    assert profile.language_source == :input_text
    refute Synthesis.compatible?(%{offer.rules | language_required?: true}, profile)
    refute Synthesis.protocol?(%{profile | interruption: :cancel})
    assert {:ok, selection} = selection(["en"], %{"voice" => "voice_12345678"})
    assert {:ok, {TTSSession, config}, settings} = prepare(selection)
    assert settings[:speech_binding].offer == offer
    assert settings[:wire_module] == TTSSocket
    assert config.voice == "voice_12345678"
    assert TTSSession.cancel_utterance(config, "ctx") == :replace_socket
  end

  test "crossed context wires and unsupported public options fail before credential lookup" do
    assert {:ok, selection} = selection([])

    for wire <- [AssemblyAI.TTSSocket, ContextTTSSocket] do
      assert {:error, _} = prepare(selection, wire_module: wire)
    end

    for invalid <- [
          %{"voice" => "voice_123456789"},
          %{"sample_rate" => 16_000},
          %{"language" => "fr"}
        ] do
      assert {:error, _} = selection([], invalid)
    end

    refute_received {:tenant_credential_resolved, _, _, _}
  end

  defp selection(languages, options \\ %{}) do
    input = %{provider: "mistral", model: @id, languages: languages, options: options}
    CapabilitySelection.new(input, :text_to_speech, [])
  end

  defp prepare(selection, overrides \\ []) do
    bindings = %{{"tenant", "mistral", "default"} => %{"api_key" => "fixture"}}

    options = [
      credential_source: {TestTenantCredentialSource, {self(), bindings}},
      text_to_speech: [providers: %{TTSSession => overrides}]
    ]

    SpeechProviderResolution.resolve_provider(selection, "tenant", options, :text_to_speech)
  end
end
