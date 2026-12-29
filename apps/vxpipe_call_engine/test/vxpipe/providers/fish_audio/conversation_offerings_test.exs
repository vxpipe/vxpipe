defmodule Vxpipe.Providers.FishAudio.ConversationOfferingsTest do
  use ExUnit.Case, async: true
  alias Vxpipe.CallEngine.CapabilityCatalog
  alias Vxpipe.CallEngine.Flow.CapabilitySelection

  alias Vxpipe.CallEngine.Speech.{
    ConversationLanguages,
    ModelLanguages,
    Models,
    Offerings,
    ResponsePath,
    TwoWay
  }

  alias Vxpipe.Providers.FishAudio.{Live, LiveSession, Realtime, RealtimeSession, STS, Voices}

  @realtime "realtime-1-mini"
  @live "live-3"
  @live_languages ~w(en zh ja es pt fr de ko)
  @realtime_voice "2321552f1b0d4120b89e59a108bfa9d7"
  @live_voice "1c8ce946e6c847e6a3b32a88cce2a1e4"

  test "Fish Audio offers two different protocols and reply owners under the same account" do
    assert {:ok, [mini, live]} = Offerings.installed(:sts, "fish_audio")

    assert {mini.id, mini.model, mini.variant, mini.protocol, mini.session, mini.default} ==
             {@realtime, Models.FishRealtime, :mini_1, Realtime, RealtimeSession, true}

    assert {live.id, live.model, live.variant, live.protocol, live.session, live.default} ==
             {@live, Models.FishLive, :live_3, Live, LiveSession, false}

    for {offer, other} <- [{mini, live}, {live, mini}] do
      assert {:ok, ^offer} = Offerings.resolve(:sts, "fish_audio", offer.id)
      assert TwoWay.voice_catalog(offer) == Voices
      assert {:ok, descriptor} = offer.session.configure(model: offer.id)
      assert descriptor.output_timing == if(offer.id == @live, do: :receipt, else: :untimed_final)
      assert TwoWay.compatible?(offer.rules, offer.protocol.speech_protocol())
      refute TwoWay.compatible?(offer.rules, other.protocol.speech_protocol())
      assert {:error, _} = offer.session.configure(model: other.id)
      assert {:error, _} = offer.protocol.new(api_key: "fixture", model: other.id)

      assert {:error, _} =
               offer.protocol.new(api_key: "fixture", model: offer.id, speech_ref: make_ref())
    end
  end

  @tag :fish_baseline
  test "both sessions require provider turns on 16 kHz input and 24 kHz output" do
    for {id, source, voice} <- [
          {@live, :speech_with_llm, @live_voice},
          {@realtime, :native_speech, @realtime_voice}
        ] do
      assert ResponsePath.resolve(:speech_to_speech, selection(id)) == source
      assert {:ok, descriptor} = STS.configure(model: id)
      assert descriptor.llm_reply? == (source == :speech_with_llm)
      assert descriptor.settings.voice == voice
      assert descriptor.input_format.sample_rate == 16_000
      assert descriptor.format.sample_rate == 24_000
      assert descriptor.turn_control_supported == ["provider"]
      assert descriptor.turn_control == "provider"

      assert descriptor.usage_identity == %{
               provider: :fish_audio,
               model: id,
               provenance: :locally_measured
             }

      assert {:error, _} = STS.configure(model: id, turn_control: "external")
      assert {:error, _} = STS.configure(model: id, voice: String.upcase(voice))
      assert {:error, _} = STS.configure(model: id, voice: String.slice(voice, 1..-1//1))
      assert {:ok, _} = STS.configure(model: id, voice: "abcdef0123456789abcdef0123456789")
    end
  end

  @tag :fish_baseline
  test "Mini distinguishes automatic input, spoken region and transcription language" do
    assert %{default: "automatic", multiple: false, values: tags} =
             ModelLanguages.descriptor(:sts, "fish_audio", @realtime)

    assert "en-US" in tags
    assert ["en-US"] = ConversationLanguages.resolve(["en-US"], :sts, "fish_audio", @realtime)
    assert {:ok, descriptor} = RealtimeSession.configure([])
    assert descriptor.output_settlement == :transcript_end
    assert descriptor.barge_in == :room
    assert {:ok, auto} = Realtime.new(api_key: "fixture")
    assert auto.language == nil

    assert %{"fish" => %{"language" => "auto"}, "audio" => %{"input" => input}} =
             Realtime.session(auto)

    assert input["transcription"] == %{}
    assert {:ok, us} = Realtime.new(api_key: "fixture", language: "en-US")

    assert %{"fish" => %{"language" => "en-US"}, "audio" => %{"input" => us_input}} =
             Realtime.session(us)

    assert us_input["transcription"] == %{"language" => "en"}

    assert us_input["turn_detection"] == %{
             "type" => "semantic_vad",
             "create_response" => true,
             "interrupt_response" => false
           }

    assert {:error, _} = Realtime.new(api_key: "fixture", language: "automatic")
  end

  @tag :fish_baseline
  test "Live 3 requires a base language and resolves the call preference before configuring speech" do
    assert %{default: "en", multiple: false, values: @live_languages} =
             ModelLanguages.descriptor(:sts, "fish_audio", @live)

    assert {:ok, %{language: "en"}} = Live.new(api_key: "fixture")
    assert {:error, _} = Live.new(api_key: "fixture", language: "en-US")
    assert {:error, _} = CapabilityCatalog.speech_options(selection(@live, ["en-US"]))
    assert ["en"] = ConversationLanguages.resolve(["en-US"], :sts, "fish_audio", @live)

    for code <- @live_languages do
      assert {:ok, options} = CapabilityCatalog.speech_options(selection(@live, [code]))
      assert {:ok, %{language: ^code}} = Live.new([api_key: "fixture"] ++ options)
      assert {:ok, descriptor} = LiveSession.configure(options)
      assert descriptor.settings.language == code
      assert descriptor.output_settlement == :generation_boundary
      assert descriptor.output_shape == :continuous
      assert descriptor.barge_in == :provider
      assert descriptor.hold == :mute
    end
  end

  @tag :fish_baseline

  test "only an omitted model picks the default. Both installed IDs route explicitly" do
    assert {:ok, default} = STS.configure([])
    assert default.settings.model == @realtime
    assert {:error, _} = STS.configure(model: nil)
    assert {:error, _} = STS.configure(model: @realtime, model: @live)
    assert {:ok, RealtimeSession} = CapabilityCatalog.adapter(selection("realtime-1-mini"))
    assert {:ok, LiveSession} = CapabilityCatalog.adapter(selection("live-3"))
  end

  for id <- ["live-4", "realtime-1", "s2.1-pro"] do
    @tag id: id, fish_lookup: true
    test "#{id} has no fallback Fish speech session even during adapter lookup", %{id: id} do
      assert {:error, _} = STS.configure(model: id)
      assert {:error, _} = CapabilityCatalog.speech_options(selection(id))
      assert {:error, _} = CapabilityCatalog.adapter(selection(id))
    end
  end

  defp selection(id, languages \\ []) do
    %CapabilitySelection{
      kind: :speech_to_speech,
      provider: "fish_audio",
      model: id,
      options: %{},
      languages: languages,
      credential_name: "default",
      provider_options: %{}
    }
  end
end
