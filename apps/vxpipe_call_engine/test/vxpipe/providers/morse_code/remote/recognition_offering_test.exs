defmodule Vxpipe.Providers.MorseCode.Remote.RecognitionOfferingTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.PlanStartup.SpeechProviderResolution
  alias Vxpipe.CallEngine.Speech.{Models, Offerings, Offering, ConversationalSTT}
  alias Vxpipe.CallEngine.{SpeechToTextRuntime, TestTenantCredentialSource}
  alias Vxpipe.Providers.MorseCode.Remote.{STT, STTSession}

  @id "morse_stt_v1"
  @provider "morse_code_api"
  @origin "https://morsecode.vxpipe.com"

  test "hosted Morse exposes its fixed transcript profile without a language field" do
    assert {:ok, offer} = Offerings.resolve(:stt, @provider, @id)
    assert offer.model == Models.MorseTranscribe and offer.default
    assert offer.upstream == @id
    assert Offering.languages(offer) == nil
    assert Offering.hints(offer, ["en"]) == []
    assert {:error, _} = Offerings.resolve(:stt, @provider, "morse")
    assert {:error, _} = select(%{languages: ["en"]})
    assert {:error, _} = select(%{options: %{base_url: @origin}})
    assert {:error, _} = select(%{options: %{model_id: @id}})
    assert {:error, _} = select(%{options: %{vad_silence_threshold_secs: 1}})
    assert {:ok, descriptor} = offer.session.configure([])
    assert descriptor.endpointing == :provider_gap
    assert descriptor.speech_start_evidence == :transcript
    refute descriptor.turn_finalize? or descriptor.finite_input?
  end

  for vad <- [false, true] do
    test "hosted Morse VAD #{vad} binds the origin and never forwards an old key to it" do
      vad = unquote(vad)
      assert {:ok, selection} = select(%{vad: vad})

      for payload <- [
            %{"base_url" => @origin},
            %{"base_url" => @origin, "api_key" => "saved-key"}
          ] do
        assert {:ok, {STTSession, config} = prepared, settings} = prepare(selection, payload)

        assert {:ok, {STTSession, public} = native, private} =
                 SpeechToTextRuntime.provider(prepared, settings)

        assert private[:speech_binding].config == config
        refute Keyword.has_key?(public, :base_url)
        refute Keyword.has_key?(public, :api_key)
        assert config.api_key == nil
        connection = STT.connection_options(config)
        assert connection.headers == []
        uri = URI.parse(connection.url)
        assert uri.scheme == "wss" and uri.host == "morsecode.vxpipe.com"
        query = URI.decode_query(uri.query)
        assert query["model_id"] == @id
        assert query["audio_format"] == "pcm_16000"
        assert query["vad_silence_threshold_secs"] == "0.84"
        assert query["commit_strategy"] == "vad"

        assert {:error, _} =
                 SpeechToTextRuntime.provider(
                   {STTSession, %{config | api_key: "saved-key"}},
                   settings
                 )

        assert {:error, _} =
                 SpeechToTextRuntime.provider(
                   {STTSession, %{config | endpoint: "wss://other.invalid"}},
                   settings
                 )

        assert {:ok, {ConversationalSTT, options}, _} =
                 SpeechToTextRuntime.conversation(selection, native, private)

        assert {:ok, descriptor} = ConversationalSTT.configure(options)
        assert descriptor.settings.vad == vad
        assert descriptor.usage_identity.provider == :morse_code_api
        assert descriptor.usage_identity.model == @id
      end

      assert {:error, _} = prepare(selection, %{"base_url" => "https://other.invalid"})
      assert {:error, _} = prepare(selection, %{"base_url" => nil, "api_key" => "saved-key"})
      assert {:error, _} = prepare(selection, %{})
    end
  end

  defp select(extra),
    do:
      CapabilitySelection.new(
        Map.merge(%{provider: @provider, model: @id}, extra),
        :speech_to_text,
        []
      )

  defp prepare(selection, payload) do
    entries = %{{"one", @provider, "default"} => payload}
    options = [credential_source: {TestTenantCredentialSource, {self(), entries}}]
    SpeechProviderResolution.resolve_provider(selection, "one", options, :speech_to_text)
  end
end
