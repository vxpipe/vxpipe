defmodule Vxpipe.CallEngine.Speech.GeminiSynthesisTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.Speech.{ConversationLanguages, Models, Offering, Offerings, Synthesis}
  alias Vxpipe.CallEngine.VoiceCatalog
  alias Vxpipe.Providers.{Google, Zenmux}

  @id "gemini-3.1-flash-tts-preview"
  @hosted "google/" <> @id

  test "one Gemini variant has two independent request protocols and voice policies" do
    assert {:ok, direct} = Offerings.resolve(:tts, "google", @id)
    assert {:ok, hosted} = Offerings.resolve(:tts, "zenmux", @hosted)
    assert direct.model == Models.GeminiTTS and hosted.model == direct.model
    assert direct.variant == hosted.variant
    refute direct.default
    assert hosted.default
    assert direct.protocol == Google.TTS and hosted.protocol == Zenmux.TTS
    assert direct.session == Google.TTSSession and hosted.session == Zenmux.TTSSession
    assert direct.upstream == @id and hosted.upstream == @hosted
    assert direct.rules.timing == :untimed_socket and hosted.rules.timing == :untimed_socket

    assert {:error, _} = Offerings.resolve(:tts, "google", @hosted)
    assert {:error, _} = Offerings.resolve(:tts, "zenmux", @id)
    assert {:error, _} = Offerings.resolve(:stt, "google", @id)

    for offer <- [direct, hosted] do
      assert {:ok, descriptor} = offer.session.configure(model: offer.id)
      assert descriptor.settings.model == offer.id
      assert descriptor.settings.voice == "Kore"
      assert descriptor.format.sample_rate == 24_000
      assert descriptor.usage_identity.provider == offer.provider
      assert descriptor.usage_identity.model == offer.id
      assert {:error, _} = offer.session.configure(sample_rate: 24_000)
      assert {:error, _} = offer.session.configure(voice: "Kore", voice: "Puck")
      assert {:error, _} = offer.session.configure(voice: "bad name")
      assert {:error, _} = offer.session.configure(model: offer.id <> "-private")
      assert {:error, _} = offer.session.configure(protocol: direct.protocol)
      assert {:error, _} = offer.protocol.new(api_key: "test", api_key: "other")
      assert :ok = offer.protocol.validate_text(String.duplicate("🇮🇳", 500))
      assert {:error, :invalid_text} = offer.protocol.validate_text(String.duplicate("a", 1001))
      assert {:error, :invalid_text} = offer.protocol.validate_text(String.duplicate("🇮🇳", 501))
    end

    assert {:ok, _} = Google.TTS.public_options(voice: "Future_Voice")
    assert {:error, _} = Zenmux.TTS.public_options(voice: "Future_Voice")
    assert {:error, _} = Zenmux.TTS.public_options(language: nil)
    assert {:error, _} = select("zenmux", @hosted, ["en-US"])
    assert {:ok, selection} = select("google", @id, ["en-US"])
    assert {:error, _} = Offering.selection_options(hosted, selection)
    assert {:ok, options} = Offering.selection_options(direct, selection)
    assert options == [language: "en-US", model: @id, voice: "Kore"]
    assert {:ok, google} = Google.TTS.new([api_key: "test"] ++ options)

    assert Google.TTS.request_body(google, "Hello").generation_config.speech_config ==
             [%{voice: "Kore", language: "en-US"}]

    assert {:ok, zenmux} = Zenmux.TTS.new(api_key: "test")
    assert URI.parse(zenmux.endpoint).path == "/api/v1/audio/speech"

    assert Zenmux.TTS.request_body(zenmux, "Hello") ==
             %{
               model: @hosted,
               input: "Hello",
               voice: "Kore",
               response_format: "pcm",
               stream: true
             }
  end

  test "a saved selection cannot resolve an adapter by provider alone" do
    alias Vxpipe.CallEngine.CapabilityCatalog

    for {provider, id, other} <- [{"google", @id, @hosted}, {"zenmux", @hosted, @id}] do
      assert {:ok, selection} = select(provider, id, [])
      crossed = %{selection | model: other}
      assert {:error, _} = CapabilityCatalog.adapter(crossed)
      assert {:error, _} = CapabilityCatalog.speech_options(crossed)
      assert {:error, _} = CapabilityCatalog.speech_options(%{selection | vad: true})

      assert {:error, _} =
               CapabilityCatalog.speech_options(%{selection | languages: ["en-US", "es-MX"]})
    end
  end

  test "both authoring pickers use the same named catalog with different public IDs" do
    for {provider, id} <- [{"google", @id}, {"zenmux", @hosted}] do
      scope = %{provider: provider, capability: "text_to_speech", model: id}
      assert {:ok, %{id: "Kore", name: "Kore"}} = VoiceCatalog.get(scope, "Kore", %{})
      assert {:ok, nil} = VoiceCatalog.get(scope, "Future_Voice", %{})
      assert {:error, _} = VoiceCatalog.get(%{scope | model: id <> "-alt"}, "Kore", %{})
    end
  end

  test "a call preference remains available to siblings in either order and concurrently" do
    prefs = ["en-US", "es-MX"]
    targets = [{"google", @id}, {"zenmux", @hosted}]

    resolve = fn {host, id} ->
      assert {:ok, offer} = Offerings.resolve(:tts, host, id)
      hints = ConversationLanguages.resolve(prefs, :tts, host, id)
      assert hints == Offering.hints(offer, prefs)
      {host, hints}
    end

    for order <- [targets, Enum.reverse(targets)] do
      assert Map.new(order, resolve) == %{"google" => ["en-US"], "zenmux" => []}

      assert Map.new(Task.async_stream(order, resolve, timeout: 5000), fn {:ok, v} -> v end) ==
               %{"google" => ["en-US"], "zenmux" => []}
    end
  end

  test "the model, protocol and host each cap what a variant may expose" do
    assert {:ok, direct} = Offerings.resolve(:tts, "google", @id)
    profile = Google.TTS.speech_protocol()
    assert Synthesis.protocol?(profile)
    refute Synthesis.protocol?(%{profile | session: Google.STTSession})
    refute Synthesis.protocol?(%{profile | transport: {:request, String}})
    refute Synthesis.protocol?(%{profile | timing: :receipt})
    refute Synthesis.protocol?(%{profile | sample_rates: [0]})
    refute Synthesis.protocol?(%{profile | completion: :flush})
    refute Synthesis.protocol?(%{profile | interruption: :ignore})

    for options <- [
          [sample_rates: [48_000]],
          [languages: ["xx-YY"]],
          [timing: :receipt],
          [voice_default: "invalid default"],
          [protocol: Zenmux.TTS],
          [provider: :zenmux],
          [private_url: "test"]
        ] do
      example = Offering.entry("test", direct.model, direct.variant, true, options)
      assert {:error, :invalid_offering} = Offering.direct(:tts, :guest, Google.TTS, [example])
    end

    host = %{
      provider: :guest,
      capability: :tts,
      protocols: [Google.TTS, Zenmux.TTS],
      limits: [languages: ["en-US"]]
    }

    defaults = [protocol: Google.TTS, languages: []]
    open = Offering.entry("original", direct.model, direct.variant, false, languages: ["en-US"])

    narrow =
      Offering.entry("restricted", direct.model, direct.variant, true,
        protocol: Zenmux.TTS,
        named_only: true,
        language_default: "input_text"
      )

    for entries <- [[open, narrow], [narrow, open]] do
      assert {:ok, choices} = Offering.new(host, defaults, entries)
      assert {:ok, first} = Offerings.fetch(choices, :tts, "guest", "original")
      assert {:ok, second} = Offerings.fetch(choices, :tts, "guest", "restricted")
      assert first.protocol == Google.TTS
      assert second.protocol == Zenmux.TTS
      assert Offering.hints(first, ["en-US"]) == ["en-US"]
      assert Offering.hints(second, ["en-US"]) == []
      assert {:ok, _} = Synthesis.validate(first, voice: "Future_Voice")
      assert {:error, _} = Synthesis.validate(second, voice: "Future_Voice")
    end

    chosen = %{open | default: true, settings: [voice_default: "Kore"]}

    for invalid <- [
          [voice_default: nil],
          [voice_default: "bad name"],
          [voice_default: "Future_Voice", named_only: true]
        ] do
      assert {:error, :invalid_offering} = Offering.new(host, defaults ++ invalid, [chosen])

      assert {:error, :invalid_offering} =
               Offering.new(%{host | limits: invalid}, defaults, [chosen])
    end

    open_host = %{narrow | settings: Keyword.put(narrow.settings, :named_only, false)}
    assert {:error, :invalid_offering} = Offering.new(host, defaults, [open_host])

    widened = %{narrow | settings: [languages: ["es-MX"]]}
    assert {:error, _} = Offering.new(host, defaults, [widened])
    assert {:error, _} = Offerings.resolve(:tts, "guest", "restricted")
  end

  defp select(provider, model, languages),
    do:
      CapabilitySelection.new(
        %{provider: provider, model: model, languages: languages},
        :text_to_speech,
        ["voice"]
      )
end
