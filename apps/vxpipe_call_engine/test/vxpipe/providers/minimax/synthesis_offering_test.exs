defmodule Vxpipe.Providers.MiniMax.SynthesisOfferingTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.PlanStartup.SpeechProviderResolution
  alias Vxpipe.CallEngine.Speech.{Offering, Offerings, Synthesis}
  alias Vxpipe.CallEngine.Speech.Models.MiniMaxSpeech
  alias Vxpipe.CallEngine.{TestTenantCredentialSource, TextToSpeechRuntime}
  alias Vxpipe.Providers.{Google, MiniMax}

  @id "speech-2.8-turbo"
  @voice "Chinese (Mandarin)_Executive"

  test "the selected socket must supply the declared timing" do
    assert {:ok, offer} = Offerings.resolve(:tts, "minimax", @id)
    assert offer.model == MiniMaxSpeech and offer.variant == :turbo_2_8
    assert offer.rules.timing == :word
    profile = offer.protocol.speech_protocol()
    assert profile.auth == :optional_region
    assert profile.voice_catalog == MiniMax.Voices
    assert profile.transport == {:context, MiniMax.TTSSocket}
    assert Synthesis.protocol?(profile)
    refute Synthesis.protocol?(%{profile | timing: :untimed_socket})
    refute Synthesis.protocol?(%{profile | timing: :receipt})
    refute Synthesis.protocol?(%{profile | transport: {:request, Google.TTSRequest}})
    refute Synthesis.protocol?(%{Google.TTS.speech_protocol() | timing: :word})
    assert {:error, _} = prepare(%{}, request_module: __MODULE__)
    assert {:error, _} = prepare(%{}, wire_module: __MODULE__)
    refute_received {:tenant_credential_resolved, _, _, _}
  end

  @tag :capture_log
  test "a low-level request with a compatible configuration still requires a timing-capable worker" do
    alias Vxpipe.CallEngine.Speech.{CapabilityTree, Session}
    tree = start_supervised!({CapabilityTree, owner: self()})
    assert {:ok, config} = MiniMax.TTS.new(api_key: "offline")

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: MiniMax.TTSSession,
               options: MiniMax.TTS.settings(config),
               private: [config: config, request_module: __MODULE__]
             )

    assert_receive {:vxpipe_speech_closed, ^session, :initialization_failed}, 1000
    refute_received {:vxpipe_speech, %{session: ^session, kind: :ready}}
  end

  test "the identical voice and word timing use the selected regional account and usage ID" do
    for {payload, host} <- [{%{}, "api.minimax.io"}, {%{"region" => "cn"}, "api.minimax.cn"}] do
      assert {:ok, {MiniMax.TTSSession, config} = selected, settings} = prepare(payload)
      assert config.endpoint == "wss://#{host}/ws/v1/t2a_v2_bidi"

      assert {:ok, {MiniMax.TTSSession, public}, private, descriptor} =
               TextToSpeechRuntime.provider(selected, settings)

      assert public == [language: "yue", model: @id, voice: @voice, sample_rate: 24_000]
      assert descriptor.usage_identity.provider == :minimax
      assert descriptor.usage_identity.model == @id
      assert descriptor.format.sample_rate == 24_000
      assert private[:wire_module] == MiniMax.TTSSocket
      assert %{descriptor: ^descriptor} = private[:speech_binding]

      assert {:ok, ^descriptor} =
               MiniMax.TTSSession.request_configuration(config)

      assert %{
               model: @id,
               language_boost: "Chinese,Yue",
               voice_setting: %{voice_id: @voice},
               subtitle_enable: true,
               subtitle_type: "word_streaming",
               audio_setting: %{sample_rate: 24_000}
             } = MiniMax.TTS.start_message(config)

      crossed = %{config | endpoint: "wss://wrong.invalid"}
      assert {:error, _} = TextToSpeechRuntime.provider({MiniMax.TTSSession, crossed}, settings)
    end

    assert {:error, _} = prepare(%{"region" => "unknown"})
    assert {:error, _} = prepare(%{"region" => nil})
  end

  test "each catalog language resolves to an explicit wire boost" do
    assert {:ok, offer} = Offerings.resolve(:tts, "minimax", @id)

    for code <- offer.rules.languages do
      assert {:ok, config} = MiniMax.TTS.new(api_key: "offline", language: code)
      assert config.language == code
      refute MiniMax.TTS.start_message(config).language_boost == "auto"
    end
  end

  test "model validation retains voice punctuation and rejects invalid text, rates and widening" do
    assert {:ok, offer} = Offerings.resolve(:tts, "minimax", @id)
    assert {:ok, %{voice: @voice}} = Synthesis.validate(offer, voice: @voice)

    for invalid <- [
          [voice: ""],
          [voice: "\nname"],
          [voice: String.duplicate("x", 129)],
          [language: "xx"],
          [sample_rate: 48_000],
          [language: "en", language: "zh"]
        ] do
      assert {:error, _} = Synthesis.validate(offer, invalid)
    end

    assert :ok = offer.model.validate_text(String.duplicate("a", 1000))
    assert {:error, :invalid_text} = offer.model.validate_text(String.duplicate("a", 1001))
    invalid = Offering.entry("test", offer.model, offer.variant, true, sample_rates: [48_000])
    assert {:error, _} = Offering.direct(:tts, :guest, offer.protocol, [invalid])
  end

  # A compatible config struct alone does not establish support for word timing.
  def accepts?(protocol), do: protocol == MiniMax.TTS
  def timing, do: :untimed_socket
  def run(_, _, _), do: raise("incompatible request reached")

  defp prepare(payload, settings \\ []) do
    input = %{
      provider: "minimax",
      model: @id,
      options: %{voice: @voice, sample_rate: 24_000},
      languages: ["yue"]
    }

    assert {:ok, selection} = CapabilitySelection.new(input, :text_to_speech, [])
    credentials = %{{"tenant", "minimax", "default"} => Map.put(payload, "api_key", "offline")}

    options = [
      credential_source: {TestTenantCredentialSource, {self(), credentials}},
      text_to_speech: [providers: %{MiniMax.TTSSession => settings}]
    ]

    SpeechProviderResolution.resolve_provider(selection, "tenant", options, :text_to_speech)
  end
end
