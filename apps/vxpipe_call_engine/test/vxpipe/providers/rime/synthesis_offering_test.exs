defmodule Vxpipe.Providers.Rime.SynthesisOfferingTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.PlanStartup.SpeechProviderResolution
  alias Vxpipe.CallEngine.Speech.{Models, Offering, Offerings, Synthesis}
  alias Vxpipe.CallEngine.{TestTenantCredentialSource, TextToSpeechRuntime}
  alias Vxpipe.Providers.{Deepgram, Rime}
  alias Vxpipe.Providers.Rime.{TTS, TTSSession, TTSSocket}

  test "the selected speaker controls language hints on a Coda offering" do
    assert {:ok, offer} = Offerings.resolve(:tts, "rime", "coda")
    assert offer.model == Models.Coda and offer.variant == :coda
    assert offer.rules.voice_parameter == :speaker
    assert offer.rules.timing == :estimated_word
    preferences = ["es-MX", "en-GB"]
    assert Offering.hints(offer, preferences) == ["en"]
    assert Offering.hints(offer, preferences, %{"speaker" => "abril"}) == ["es"]
    assert Offering.hints(offer, preferences, %{"speaker" => "unknown"}) == []
    profile = offer.protocol.speech_protocol()
    assert profile.transport == {:persistent, TTSSocket}
    assert profile.provenance == :provider_reported
    assert profile.completion == :done
    assert profile.interruption == :drain
    refute Synthesis.protocol?(%{profile | timing: :word})
    refute Synthesis.protocol?(%{profile | interruption: :cancel})
    refute Synthesis.protocol?(%{profile | transport: {:persistent, Deepgram.TTSSocket}})
  end

  test "a restricted offering honors its own speaker default" do
    entry = Offering.entry("coda", Models.Coda, :coda, true, voice_default: "abril")
    assert {:ok, [offer]} = Offering.direct(:tts, :rime, TTS, [entry])
    assert Offering.hints(offer, ["en", "es"]) == ["es"]
    assert Offering.hints(offer, ["en", "es"], %{"speaker" => "astra"}) == ["en"]
    assert {:ok, direct} = Offerings.resolve(:tts, "rime", "coda")
    assert Offering.hints(direct, ["en", "es"]) == ["en"]
  end

  test "a restriction cannot silently drop a literal language default" do
    invalid = Offering.entry("coda", Models.Coda, :coda, true, languages: ["es"])
    assert {:error, :invalid_offering} = Offering.direct(:tts, :rime, TTS, [invalid])
  end

  test "provider-specific speaker, explicit language, PCM and usage survive the handoff" do
    for rate <- [8_000, 16_000, 24_000, 48_000], language <- [nil, "es"] do
      languages = if language, do: [language], else: []
      assert {:ok, choice} = selection(%{"speaker" => "abril", "sample_rate" => rate}, languages)
      assert {:ok, {TTSSession, config} = prepared, settings} = prepare(choice)

      assert {:ok, {TTSSession, public}, _, descriptor} =
               TextToSpeechRuntime.provider(prepared, settings)

      assert descriptor.usage_identity == %{
               provider: :rime,
               model: :coda,
               provenance: :provider_reported
             }

      assert descriptor.format.sample_rate == rate
      assert public[:speaker] == "abril"

      assert %{headers: [{"Authorization", "Bearer fixture"}], url: url} =
               TTS.connection_options(config)

      expected = %{
        "speaker" => "abril",
        "modelId" => "coda",
        "audioFormat" => "pcm",
        "samplingRate" => Integer.to_string(rate),
        "segment" => "never"
      }

      expected = if language, do: Map.put(expected, "lang", language), else: expected
      assert URI.decode_query(URI.new!(url).query) == expected
    end

    assert {:error, _} = selection(%{"voice" => "astra"}, [])
    assert {:error, _} = selection(%{"speaker" => "invalid speaker"}, [])
    assert {:error, _} = selection(%{"sample_rate" => 22_050}, [])
    assert {:error, _} = selection(%{}, ["en-US"])
  end

  test "private persistent session preparation is tied to one wire and one credential" do
    assert {:ok, choice} = selection(%{}, [])
    assert {:ok, {TTSSession, config} = selected, settings} = prepare(choice)
    assert settings[:speech_binding].offer.protocol == Rime.TTS
    assert settings[:wire_module] == TTSSocket

    assert {:error, _} =
             TextToSpeechRuntime.provider(
               selected,
               Keyword.put(settings, :wire_module, Deepgram.TTSSocket)
             )

    assert {:error, _} =
             TextToSpeechRuntime.provider({TTSSession, %{config | api_key: "other"}}, settings)
  end

  test "rejects a crossed socket even on unbound direct configuration" do
    assert {:ok, config} = TTS.new(api_key: "fixture")

    assert {:error, _} =
             TextToSpeechRuntime.provider({TTSSession, config}, wire_module: Deepgram.TTSSocket)

    assert {:ok, choice} = selection(%{}, [])
    assert {:error, _} = prepare(choice, wire_module: Deepgram.TTSSocket)
    refute_received {:tenant_credential_resolved, _, _, _}
  end

  test "a low-level session refuses a socket that cannot send or close" do
    alias Vxpipe.CallEngine.Speech.{CapabilityTree, Session}
    tree = start_supervised!({CapabilityTree, owner: self()})
    assert {:ok, config} = TTS.new(api_key: "fixture")

    assert {:ok, allocation, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: TTSSession,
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

  def accepts?(_), do: true

  def start_link(options) do
    send(options[:transport_options][:observer], :wrong_socket_started)
    {:error, :unexpected_socket}
  end

  defp selection(options, languages) do
    input = %{provider: "rime", model: "coda", options: options, languages: languages}
    CapabilitySelection.new(input, :text_to_speech, [])
  end

  defp prepare(selection, overrides \\ []) do
    bindings = %{{"tenant", "rime", "default"} => %{"api_key" => "fixture"}}

    options = [
      credential_source: {TestTenantCredentialSource, {self(), bindings}},
      text_to_speech: [providers: %{TTSSession => overrides}]
    ]

    SpeechProviderResolution.resolve_provider(selection, "tenant", options, :text_to_speech)
  end
end
