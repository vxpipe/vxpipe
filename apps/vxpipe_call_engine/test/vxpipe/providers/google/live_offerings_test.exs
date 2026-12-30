defmodule Vxpipe.Providers.Google.LiveOfferingsTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.{CapabilityCatalog, Flow.CapabilitySelection}
  alias Vxpipe.CallEngine.Speech.{Models.GeminiLive, Offering, Offerings, TwoWay}
  alias Vxpipe.CallEngine.VoiceCatalog.NamedVoices
  alias Vxpipe.Providers.Google.{Duplex, DuplexSession, Speech, STS, STSSession, Voices}

  @turns [
    {"gemini-live-1", :live_1, Voices},
    {"gemini-4-live", :live_4, Voices},
    {"gemini-3.8-live", :live_3_8, NamedVoices}
  ]
  @duplex "gemini-live-duplex-1"

  test "catalog order and direct omitted defaults stay independent" do
    assert {:ok, offers} = Offerings.installed(:sts, "google")
    assert Enum.map(offers, & &1.id) == Enum.map(@turns, &elem(&1, 0)) ++ [@duplex]
    assert [%{id: "gemini-live-1"}] = Enum.filter(offers, & &1.default)
    assert Enum.map(Speech.models(), & &1.id) == Enum.map(offers, & &1.id)
    assert {:ok, %{model: "gemini-3.8-live"}} = STS.new(api_key: "fixture")
    assert {:ok, %{settings: %{model: "gemini-3.8-live"}}} = Speech.configure([])
    assert {:ok, %{settings: %{model: @duplex}}} = DuplexSession.configure([])
    assert {:error, _} = Offerings.resolve(:sts, "google", "gemini-live-1-other")
    assert {:error, _} = STSSession.configure(model: @duplex)
    assert {:error, _} = DuplexSession.configure(model: "gemini-live-1")
  end

  for {id, variant, catalog} <- @turns do
    @tag id: id, variant: variant, catalog: catalog
    test "#{id} preserves optional word timing, controls, media and its own voice source", ctx do
      assert {:ok, offer} = Offerings.resolve(:sts, "google", ctx.id)
      assert offer.model == GeminiLive and offer.variant == ctx.variant
      assert offer.protocol == STS and offer.session == STSSession
      assert TwoWay.voice_catalog(offer) == ctx.catalog
      assert offer.rules.reasoning == :native
      assert offer.rules.timing == :optional_word
      assert offer.rules.voice_default == "Kore"
      assert offer.rules.controls == ["provider", "external"]
      assert TwoWay.accepts_notices?(offer)
      assert {:ok, public} = STS.public_options(model: ctx.id)
      refute Map.has_key?(public, :language)

      if ctx.catalog == NamedVoices do
        assert Offering.languages(offer) == nil
        assert {:error, _} = STS.public_options(model: ctx.id, language: "en-US")
      else
        assert %{default: "en-US", values: choices} = Offering.languages(offer)
        assert "en-US" in choices
        assert {:ok, %{language: "en-US"}} = STS.public_options(model: ctx.id, language: "en-US")
      end

      for turn <- offer.rules.controls do
        options = [model: ctx.id, turn_control: turn]
        assert {:ok, config} = STS.new([api_key: "fixture"] ++ options)
        assert STS.setup(config)["setup"]["model"] == "models/" <> ctx.id
        assert {:ok, descriptor} = Speech.configure(options)
        assert descriptor.settings.model == ctx.id and descriptor.settings.voice == "Kore"
        assert descriptor.turn_control == turn

        assert descriptor.endpointing ==
                 if(turn == "external", do: :external, else: :provider_semantic)

        assert descriptor.speech_start? == (turn == "provider")

        assert descriptor.usage_identity == %{
                 provider: :google,
                 model: ctx.id,
                 provenance: :provider_reported
               }

        assert descriptor.input_format.sample_rate == 16_000 and
                 descriptor.format.sample_rate == 24_000

        assert descriptor.input_transcript? and descriptor.output_transcript?
        assert descriptor.hold == :stop and descriptor.output_on_hold == :drain

        assert descriptor.output_shape == :turns and
                 descriptor.output_settlement == :generation_boundary

        assert descriptor.barge_in == :room and descriptor.tool_cancellation?
        assert descriptor.continuity == :resumption_handle
        refute descriptor.response_start?

        assert {:ok, %{response_start?: true}} =
                 STSSession.configure([response_start?: true] ++ options)
      end
    end
  end

  test "only an exact offering can supply the adapter and public Flow options" do
    selection = %CapabilitySelection{
      provider: "google",
      model: "gemini-live-1",
      kind: :speech_to_speech,
      credential_name: "live",
      options: %{},
      provider_options: %{},
      languages: ["en-US"]
    }

    assert {:ok, STSSession} = CapabilityCatalog.adapter(selection)

    assert {:ok,
            [language: "en-US", model: "gemini-live-1", voice: "Kore", turn_control: "provider"]} =
             CapabilityCatalog.speech_options(selection)

    assert {:ok, DuplexSession} = CapabilityCatalog.adapter(%{selection | model: @duplex})

    assert {:error, :unsupported_capability} =
             CapabilityCatalog.adapter(%{selection | model: "gemini-absent"})

    for invalid <- [
          %{selection | languages: ["en-US", "fr"]},
          %{selection | vad: true},
          %{selection | options: %{"protocol" => "other"}},
          %{selection | provider_options: %{"turn_control" => "external"}}
        ] do
      assert {:error, :unsupported_capability} = CapabilityCatalog.speech_options(invalid)
    end
  end

  test "duplex has its own lifecycle, language defaults and protocol" do
    assert {:ok, offer} = Offerings.resolve(:sts, "google", @duplex)
    assert offer.model == GeminiLive and offer.variant == :duplex_1
    assert offer.protocol == Duplex and offer.session == DuplexSession
    assert TwoWay.voice_catalog(offer) == Voices
    assert offer.rules.timing == :local_burst
    assert offer.rules.reasoning == :native
    refute TwoWay.accepts_notices?(offer)
    assert {:ok, config} = Duplex.new(api_key: "fixture")
    assert URI.parse(config.url).path == "/v1beta/interactions/live"
    assert {:ok, descriptor} = Speech.configure(model: @duplex)

    assert descriptor.settings == %{
             model: @duplex,
             voice: "Fola",
             language: "en-US",
             turn_control: "provider"
           }

    assert descriptor.usage_identity == %{
             provider: :google,
             model: @duplex,
             provenance: :locally_measured
           }

    assert descriptor.input_format.sample_rate == 16_000 and
             descriptor.format.sample_rate == 24_000

    assert descriptor.turn_control_supported == ["provider"]

    assert descriptor.response_start? and descriptor.input_transcript? and
             descriptor.output_transcript?

    assert descriptor.output_settlement == :transcript_end and
             descriptor.output_shape == :continuous

    assert descriptor.barge_in == :provider and descriptor.hold == :mute
    assert descriptor.continuity == :resumption_handle
    refute descriptor.history_reconciliation?
    assert descriptor.output_on_hold == :interrupt
    refute descriptor.tool_cancellation?
    assert {:error, _} = Duplex.public_options(turn_control: "external")
    assert {:error, _} = Duplex.public_options(language: nil)
    assert {:error, _} = DuplexSession.configure(response_start?: false)
  end

  test "both directions must match the positive integer PCM rates before discovery" do
    protocol = STS.speech_protocol()
    rules = GeminiLive.variant(:live_1)
    assert TwoWay.protocol?(protocol)
    assert TwoWay.compatible?(rules, protocol)

    for {field, rate} <- [
          input_rate: 16_000.0,
          output_rate: 24_000.0,
          input_rate: 0,
          output_rate: -1
        ] do
      invalid = %{protocol | profile: Map.replace!(protocol.profile, field, rate)}
      refute TwoWay.protocol?(invalid)
      refute TwoWay.compatible?(Map.replace!(rules, field, rate), protocol)
      refute TwoWay.compatible?(rules, invalid)
      refute TwoWay.compatible?(Map.replace!(rules, field, rate), invalid)
    end
  end

  test "no declaration can transplant a sibling protocol or widen a restricted turn mode" do
    assert {:ok, live} = Offerings.resolve(:sts, "google", "gemini-live-1")
    assert {:ok, duplex} = Offerings.resolve(:sts, "google", @duplex)
    refute TwoWay.compatible?(live.rules, Duplex.speech_protocol())
    refute TwoWay.compatible?(duplex.rules, STS.speech_protocol())

    for {offer, protocol, settings} <- [
          {live, Duplex, []},
          {duplex, STS, []},
          {duplex, Duplex, [controls: ["external"]]},
          {live, STS, [controls: []]},
          {live, STS, [controls: ["agent"]]},
          {duplex, Duplex, [private_notices?: true]},
          {duplex, Duplex, [timing: :optional_word]},
          {live, STS, [voice_default: "voice_custom"]},
          {live, STS, [languages: ["xx-XX"]]},
          {duplex, Duplex, [languages: ["fr"]]},
          {live, STS, [unknown: true]}
        ] do
      entry = Offering.entry(offer.id, offer.model, offer.variant, true, settings)
      assert {:error, :invalid_offering} = Offering.direct(:sts, :google, protocol, [entry])
    end
  end
end
