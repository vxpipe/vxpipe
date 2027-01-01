defmodule Vxpipe.CallEngine.Speech.NativeRecognizersTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.PlanStartup.SpeechProviderResolution
  alias Vxpipe.CallEngine.Speech.{Models, Offering, Offerings}
  alias Vxpipe.CallEngine.{SpeechToTextRuntime, TestTenantCredentialSource}
  alias Vxpipe.Providers.{FishAudio, Google, Mistral}

  @voxtral "voxtral-mini-transcribe-realtime-3-0"
  @new_voxtral "voxtral-mini-transcribe-realtime-3-1"
  @fish "transcribe-stream-1"
  @gemini "gemini-3.5-transcribe-live"

  for {provider, id, model, languages, invalid} <- [
        {"mistral", @new_voxtral, Models.VoxtralTranscribe, ["fr"], ["en", "fr"]},
        {"mistral", @voxtral, Models.VoxtralTranscribe, ["fr"], ["en", "fr"]},
        {"fish_audio", @fish, Models.FishTranscribe, [], ["en"]},
        {"google", @gemini, Models.GeminiTranscribe, ["fr-FR", "en-US"], ["fr-FR", "fr-FR"]}
      ] do
    test "#{id} prepares two isolated attempts per engine VAD mode" do
      provider = unquote(provider)
      id = unquote(id)
      hints = unquote(languages)
      assert {:ok, offer} = Offerings.resolve(:stt, provider, id)
      assert offer.model == unquote(model)
      assert offer.default == (id != @voxtral)
      assert {:error, _} = select(provider, id, unquote(invalid), false)
      assert {:error, _} = select(provider, id <> "-alt", [], false)
      assert {:error, _} = offer.session.configure(model: id, sample_rate: 16_000.0)
      assert {:error, _} = offer.session.configure(model: id, model: id)

      for vad <- [false, true] do
        assert {:ok, selection} = select(provider, id, hints, vad)
        assert {:ok, public} = Offering.selection_options(offer, selection)
        assert {:ok, descriptor} = offer.session.configure(public)
        assert descriptor.usage_identity.provider == offer.provider
        assert descriptor.usage_identity.model == id
        assert {:ok, first, settings} = prepare(selection, "first")
        assert {:ok, second, _} = prepare(selection, "second")
        assert {:error, :invalid_configuration} = SpeechToTextRuntime.provider(second, settings)
        assert {:ok, {session, ^public}, private} = SpeechToTextRuntime.provider(first, settings)
        assert session == offer.session
        assert private[:speech_binding].descriptor == descriptor

        assert {:error, _} =
                 SpeechToTextRuntime.provider(first, Keyword.put(settings, :wire_module, String))

        assert_protocol(private[:config], descriptor)
      end
    end
  end

  test "only local Voxtral endpointing waits out the three second timeout and delayed text" do
    alias Vxpipe.CallEngine.Speech.Recognition
    assert {:ok, offer} = Offerings.resolve(:stt, "mistral", @voxtral)
    profile = offer.protocol.speech_protocol()
    refute Recognition.protocol?(Map.put(profile, :final_wait_ms, 10_001))

    for {provider, id, vad, wait} <- [
          {"mistral", @voxtral, true, 4_000},
          {"mistral", @voxtral, false, nil},
          {"fish_audio", @fish, true, nil},
          {"google", @gemini, true, nil}
        ] do
      assert {:ok, selection} = select(provider, id, [], vad)
      assert {:ok, prepared, settings} = prepare(selection, "one")
      assert {:ok, native, private} = SpeechToTextRuntime.provider(prepared, settings)

      assert {:ok, _public, conversational} =
               SpeechToTextRuntime.conversation(selection, native, private)

      assert conversational[:final_wait_ms] == wait
    end
  end

  test "reported and measured recognition require explicit usage provenance" do
    alias Vxpipe.CallEngine.Speech.Recognition
    assert {:ok, offer} = Offerings.resolve(:stt, "google", @gemini)
    profile = offer.protocol.speech_protocol()
    assert profile.provenance == :provider_reported
    refute Recognition.protocol?(Map.delete(profile, :provenance))
    refute Recognition.protocol?(%{profile | provenance: :estimated})
    assert offer.upstream == "models/" <> @gemini
  end

  test "Gemini omits the language field entirely for automatic transcription" do
    assert {:ok, offer} = Offerings.resolve(:stt, "google", @gemini)
    assert {:ok, opts} = offer.session.configure([])
    refute Map.has_key?(opts.settings, :languages)
    assert {:ok, config} = Google.STT.new(api_key: "offline")
    assert Google.STT.setup(config)["setup"]["inputAudioTranscription"] == %{}
  end

  defp assert_protocol(%Mistral.STT{} = config, descriptor) do
    assert descriptor.eager_end? and descriptor.resume? and descriptor.finite_input?
    refute descriptor.turn_finalize?
    assert descriptor.endpointing == :provider_semantic
    assert descriptor.usage_identity.provenance == :locally_measured
    assert Mistral.STT.session_settings(config)["language"] == "fr"

    assert URI.parse(Mistral.STT.connection_options(config).url).query ==
             "model=" <> descriptor.usage_identity.model
  end

  defp assert_protocol(%FishAudio.STT{} = config, descriptor) do
    assert descriptor.turn_finalize? and descriptor.finite_input?
    refute descriptor.resume? or descriptor.eager_end?
    assert descriptor.endpointing == :provider_gap
    assert descriptor.usage_identity.provenance == :locally_measured
    assert {"model", @fish} in FishAudio.STT.connection_options(config).headers
  end

  defp assert_protocol(%Google.STT{} = config, descriptor) do
    assert descriptor.turn_finalize?
    refute descriptor.finite_input?
    assert descriptor.endpointing == :provider_semantic
    assert descriptor.usage_identity.provenance == :provider_reported
    setup = Google.STT.setup(config)["setup"]
    assert setup["model"] == "models/" <> @gemini
    assert setup["inputAudioTranscription"]["languageCodes"] == ["fr-FR", "en-US"]
  end

  defp select(provider, id, languages, vad) do
    CapabilitySelection.new(
      %{provider: provider, model: id, languages: languages, vad: vad},
      :speech_to_text,
      []
    )
  end

  defp prepare(selection, tenant) do
    entries = %{{tenant, selection.provider, "default"} => %{"api_key" => "offline"}}
    options = [credential_source: {TestTenantCredentialSource, {self(), entries}}]
    SpeechProviderResolution.resolve_provider(selection, tenant, options, :speech_to_text)
  end
end
