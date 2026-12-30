defmodule Vxpipe.Providers.ElevenLabs.SynthesisOfferingTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.PlanStartup.SpeechProviderResolution
  alias Vxpipe.CallEngine.Speech.{ConversationLanguages, Models, Offerings, Synthesis}
  alias Vxpipe.CallEngine.{TestTenantCredentialSource, TextToSpeechRuntime}
  alias Vxpipe.Providers.ElevenLabs.{TTS, TTSSession}

  @flash "eleven_flash_v2_5"
  @multi "eleven_multilingual_v2"
  @voice "JBFqnCBsd6RMkjVDRZzb"

  for {id, variant} <- [{@flash, :flash_v2_5}, {@multi, :multilingual_v2}] do
    @tag id: id, variant: variant
    test "#{id} selects character timing and drains its submitted context on interruption", ctx do
      assert {:ok, offer} = Offerings.resolve(:tts, "elevenlabs", ctx.id)
      assert offer.model == Models.ElevenTTS and offer.variant == ctx.variant
      assert offer.default == (ctx.id == @flash)
      assert offer.rules.timing == :character
      assert offer.rules.voice_required?
      assert offer.rules.sample_rates == [8_000, 16_000, 24_000, 48_000]
      profile = offer.protocol.speech_protocol()
      assert profile.interruption == :drain_context
      refute Synthesis.protocol?(%{profile | interruption: :cancel})
      assert {:ok, selection} = selection(ctx.id, [])
      assert {:error, _} = prepare(selection, wire_module: Vxpipe.Providers.AssemblyAI.TTSSocket)
      refute_received {:tenant_credential_resolved, _, _, _}
      assert {:ok, {TTSSession, config}, settings} = prepare(selection)
      assert settings[:speech_binding].offer == offer
      assert settings[:wire_module] == Vxpipe.CallEngine.Speech.ContextTTSSocket
      assert TTSSession.cancel_utterance(config, "ctx") == nil
    end

    @tag id: id
    test "#{id} preserves the named voice, four PCM rates and exact socket language field", %{
      id: id
    } do
      assert {:error, _} = TTS.new(model: id, api_key: "fixture")
      assert {:error, _} = TTS.public_options(model: id, voice: "../other")
      assert {:error, _} = TTS.public_options(model: id, voice: @voice, sample_rate: 44_100)
      assert {:ok, absent} = TTS.public_options(model: id, voice: @voice, language: nil)
      refute Map.has_key?(absent, :language)
      preferences = if id == @flash, do: ["es"], else: []
      assert ConversationLanguages.resolve(["es-MX"], :tts, "elevenlabs", id) == preferences

      inputs =
        if id == @flash do
          [[], ["es"]]
        else
          assert {:error, _} = selection(id, ["es"])
          assert {:error, _} = TTS.public_options(model: id, voice: @voice, language: "es")
          [[]]
        end

      for codes <- inputs, rate <- [8_000, 16_000, 24_000, 48_000] do
        assert {:ok, selected} = selection(id, codes, rate)
        assert {:ok, {TTSSession, config} = prepared, settings} = prepare(selected)

        assert {:ok, {TTSSession, _}, _, descriptor} =
                 TextToSpeechRuntime.provider(prepared, settings)

        assert descriptor.usage_identity.provider == :elevenlabs
        assert descriptor.usage_identity.model == id
        assert descriptor.format.sample_rate == rate
        assert %{url: url, headers: [{"xi-api-key", "fixture"}]} = TTS.connection_options(config)
        uri = URI.new!(url)
        assert uri.path == "/v1/text-to-speech/#{@voice}/multi-stream-input"
        language = if codes == [], do: %{}, else: %{"language_code" => "es"}

        assert URI.decode_query(uri.query) ==
                 Map.merge(language, %{
                   "model_id" => id,
                   "output_format" => "pcm_#{rate}",
                   "inactivity_timeout" => "180",
                   "sync_alignment" => "true"
                 })
      end
    end
  end

  defp selection(id, languages, rate \\ 16_000) do
    input = %{
      provider: "elevenlabs",
      model: id,
      languages: languages,
      options: %{"voice" => @voice, "sample_rate" => rate}
    }

    CapabilitySelection.new(input, :text_to_speech, [])
  end

  defp prepare(selection, overrides \\ []) do
    bindings = %{{"tenant", "elevenlabs", "default"} => %{"api_key" => "fixture"}}

    options = [
      credential_source: {TestTenantCredentialSource, {self(), bindings}},
      text_to_speech: [providers: %{TTSSession => overrides}]
    ]

    SpeechProviderResolution.resolve_provider(selection, "tenant", options, :text_to_speech)
  end
end
