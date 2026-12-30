defmodule Vxpipe.Providers.MorseCode.Remote.SynthesisOfferingTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.PlanStartup.SpeechProviderResolution
  alias Vxpipe.CallEngine.Speech.{Models, Offerings, Offering, Synthesis}
  alias Vxpipe.CallEngine.{TestTenantCredentialSource, TextToSpeechRuntime}
  alias Vxpipe.Providers.MorseCode.Remote.{TTS, TTSSession}

  @id "morse_v1"
  @provider "morse_code_api"
  @origin "https://morsecode.vxpipe.com"

  test "the remote offering exposes one fixed tone with no language or local options" do
    assert {:ok, offer} = Offerings.resolve(:tts, @provider, @id)
    assert offer.model == Models.MorseTTS and offer.variant == :v1 and offer.default
    assert offer.rules.timing == :untimed_control
    assert Offering.languages(offer) == nil
    assert Offering.hints(offer, ["en"]) == []
    profile = offer.protocol.speech_protocol()
    assert profile.auth == :origin
    assert profile.interruption == :drain_context
    assert profile.voice_catalog == :finite

    assert [
             %{
               id: @id,
               voices: %{
                 type: :list,
                 parameter: "voice",
                 values: [%{id: "morse", name: "Morse 700 Hz", default: true}]
               }
             }
           ] = TTSSession.models()

    refute Synthesis.protocol?(%{profile | timing: :word})
    assert {:error, _} = Offerings.resolve(:tts, @provider, "morse")
    assert {:error, _} = Offerings.resolve(:tts, "morse_code", @id)
    assert {:error, _} = select(%{languages: ["en"]})

    for option <- [
          %{unit_duration_ms: 20},
          %{base_url: @origin},
          %{voice: "other"},
          %{sample_rate: 22_050}
        ] do
      assert {:error, _} = select(%{options: option})
    end
  end

  test "finite voice declarations reject non-boolean restrictions without raising" do
    profile = TTS.speech_protocol()

    for flag <- [nil, "true", false] do
      refute Synthesis.protocol?(%{profile | named_only: flag})
    end
  end

  test "no host can broaden the fixed voice or bind an unknown variant" do
    for {variant, limits} <- [
          {:v1, [named_only: false]},
          {:v1, [voice_default: "other"]},
          {:other, []}
        ] do
      entry = Offering.entry(@id, Models.MorseTTS, variant, true, limits)
      assert {:error, :invalid_offering} = Offering.direct(:tts, :morse_code_api, TTS, [entry])
    end
  end

  test "a tenant origin controls all four output rates and never receives a saved key" do
    for rate <- [8_000, 16_000, 24_000, 48_000],
        payload <- [%{"base_url" => @origin}, %{"base_url" => @origin, "api_key" => "saved-key"}] do
      assert {:ok, selection} = select(%{options: %{sample_rate: rate}})
      assert {:ok, {TTSSession, config} = prepared, settings} = prepare(selection, payload)

      assert {:ok, {TTSSession, public}, _, descriptor} =
               TextToSpeechRuntime.provider(prepared, settings)

      assert public == [model: @id, voice: "morse", sample_rate: rate]

      assert descriptor.usage_identity == %{
               provider: :morse_code_api,
               model: @id,
               provenance: :locally_measured
             }

      assert descriptor.format.sample_rate == rate

      assert TextToSpeechRuntime.descriptor_cache_identity(prepared, descriptor) ==
               :crypto.hash(
                 :sha256,
                 :erlang.term_to_binary({descriptor.cache_identity, config.endpoint})
               )

      assert config.api_key == nil
      assert %{headers: [], url: url} = TTS.connection_options(config)
      uri = URI.new!(url)

      assert {uri.scheme, uri.host, uri.path} ==
               {"wss", "morsecode.vxpipe.com", "/v1/text-to-speech/morse/multi-stream-input"}

      assert URI.decode_query(uri.query) == %{
               "model_id" => @id,
               "output_format" => "pcm_#{rate}",
               "auto_mode" => "true",
               "inactivity_timeout" => "180"
             }

      refute inspect(TTS.open_utterance(config, "ctx", "E")) =~ "saved-key"
    end
  end

  test "preparation binds the private origin, credential and transport" do
    assert {:ok, selection} = select(%{})

    assert {:ok, {TTSSession, config} = selected, settings} =
             prepare(selection, %{"base_url" => @origin})

    assert {:error, _} =
             TextToSpeechRuntime.provider(
               {TTSSession, %{config | endpoint: "https://other.invalid"}},
               settings
             )

    assert {:error, _} =
             TextToSpeechRuntime.provider(
               selected,
               Keyword.put(settings, :wire_options, observer: self())
             )

    assert {:error, _} =
             TextToSpeechRuntime.provider(selected, Keyword.delete(settings, :speech_binding))

    assert {:ok, _, private, _} = TextToSpeechRuntime.provider(selected, settings)

    stale =
      Keyword.put(
        settings,
        :credential_identity,
        Map.put(settings[:credential_identity], "version", :old)
      )

    assert {:error, _} = TextToSpeechRuntime.provider(selected, stale)
    assert private[:speech_binding].config == config
  end

  test "reject a crossed socket before credential lookup" do
    assert {:ok, selection} = select(%{})

    assert {:error, _} =
             prepare(selection, %{"base_url" => @origin},
               wire_module: Vxpipe.Providers.Deepgram.TTSSocket
             )

    refute_received {:tenant_credential_resolved, _, _, _}
  end

  defp select(extra),
    do:
      CapabilitySelection.new(
        Map.merge(%{provider: @provider, model: @id}, extra),
        :text_to_speech,
        []
      )

  defp prepare(selection, payload, overrides \\ []) do
    entries = %{{"one", @provider, "default"} => payload}

    options = [
      credential_source: {TestTenantCredentialSource, {self(), entries}},
      text_to_speech: [providers: %{TTSSession => overrides}]
    ]

    SpeechProviderResolution.resolve_provider(selection, "one", options, :text_to_speech)
  end
end
