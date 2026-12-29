defmodule Vxpipe.Providers.ElevenLabs.RealtimeOfferingsTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.Speech.{Models, Offering, Offerings, TwoWay}
  alias Vxpipe.CallEngine.Speech.Realtime.RealtimeOpening
  alias Vxpipe.CallEngine.PlanStartup.SpeechToSpeechActivation
  alias Vxpipe.CallEngine.SpeechToSpeechRuntime
  alias Vxpipe.Providers.ElevenLabs.{Realtime, RealtimeSession, Voices}

  @mini "eleven_realtime_v1_mini"
  @max "eleven_realtime_v1_max"

  test "a second lookup reconstructs the exact identity pinned before activation" do
    for id <- [@mini, @max] do
      assert {:ok, first} = Offerings.resolve(:sts, "elevenlabs", id)
      assert {:ok, second} = Realtime.offering(model: id)
      assert first === second
    end
  end

  test "Realtime and Gemini cannot exchange their reply completion signals" do
    for {provider, id, other} <- [
          {"elevenlabs", @max, :generation_boundary},
          {"google", "gemini-live-1", :transcript_end}
        ] do
      assert {:ok, offer} = Offerings.resolve(:sts, provider, id)
      protocol = offer.protocol.speech_protocol()
      assert TwoWay.compatible?(offer.rules, protocol)

      refute TwoWay.compatible?(offer.rules, %{
               protocol
               | profile: %{protocol.profile | settlement: other}
             })
    end
  end

  test "an offering cannot advertise input, hold or continuity behavior rejected at allocation" do
    for {provider, id, fields} <- [
          {"elevenlabs", @mini, [input_cutover: :reuse]},
          {"google", "gemini-live-duplex-1", [input_cutover: :close]},
          {"elevenlabs", @mini, [continuity: :unknown]},
          {"elevenlabs", @mini, [output_on_hold: :replay]}
        ] do
      assert {:ok, offer} = Offerings.resolve(:sts, provider, id)
      protocol = offer.protocol.speech_protocol()
      assert TwoWay.compatible?(offer.rules, protocol)

      refute TwoWay.compatible?(offer.rules, %{
               protocol
               | profile: struct!(protocol.profile, fields)
             })
    end
  end

  test "a malformed direct language flag fails declaration without raising" do
    assert {:ok, offer} = Realtime.offering(model: @mini)

    for invalid <- [nil, "true"] do
      assert {:error, :invalid_configuration} =
               TwoWay.narrow(%{offer.rules | direct_language?: invalid}, [], offer)
    end
  end

  test "only a model with a direct language validator can retain its wider code syntax" do
    assert {:ok, offer} = Realtime.offering(model: @mini)
    assert {:error, _} = TwoWay.narrow(offer.rules, [], %{offer | model: Models.GPTLive})
    assert {:ok, rules} = TwoWay.narrow(offer.rules, [languages: ["en"]], offer)
    limited = %{offer | rules: rules}
    assert {:ok, %{language: "en"}} = TwoWay.validate(limited, language: "en")

    for language <- ["fr-ca", "pt-br"] do
      assert {:ok, _} = TwoWay.validate(offer, language: language)
      assert {:error, _} = TwoWay.validate(limited, language: language)
    end
  end

  test "only the installed Mini and Max conversational variants can be selected" do
    assert {:ok, offers} = Offerings.installed(:sts, "elevenlabs")
    assert Enum.map(offers, &{&1.id, &1.default}) == [{@mini, true}, {@max, false}]
    assert {:ok, %{model: @mini, voice: "brian"}} = Realtime.new(api_key: "fixture")

    for unsupported <- ["eleven_realtime_v1", "eleven_flash_v2_5", "scribe_v2_realtime"] do
      assert {:error, _} = Offerings.resolve(:sts, "elevenlabs", unsupported)
      assert {:error, _} = RealtimeSession.configure(model: unsupported)
    end
  end

  for {id, variant, other} <- [{@mini, :v1_mini, @max}, {@max, :v1_max, @mini}] do
    @tag id: id, variant: variant, other: other
    test "#{id} keeps native turns, room interruption and the account voice catalog", ctx do
      assert {:ok, offer} = Offerings.resolve(:sts, "elevenlabs", ctx.id)
      assert offer.model == Models.ElevenRealtime and offer.variant == ctx.variant
      assert offer.session == RealtimeSession and offer.protocol == Realtime
      assert offer.rules.reasoning == :native
      assert TwoWay.voice_catalog(offer) == Voices
      assert TwoWay.accepts_notices?(offer)
      assert {:ok, descriptor} = RealtimeSession.configure(model: ctx.id)

      assert descriptor.settings == %{
               model: ctx.id,
               voice: "brian",
               turn_control: "provider",
               input_sample_rate: 24_000,
               output_sample_rate: 24_000
             }

      assert descriptor.input_format.sample_rate == 24_000 and
               descriptor.format.sample_rate == 24_000

      assert descriptor.turn_control_supported == ["provider"]
      assert descriptor.endpointing == :provider_semantic and descriptor.barge_in == :room
      assert descriptor.hold == :stop and descriptor.input_cutover == :close
      assert descriptor.output_on_hold == :interrupt and descriptor.output_shape == :turns

      assert descriptor.output_settlement == :transcript_end and
               descriptor.output_timing == :untimed_final

      assert descriptor.continuity == :none and descriptor.tool_cancellation?

      assert descriptor.usage_identity == %{
               provider: :elevenlabs,
               model: ctx.id,
               provenance: :locally_measured
             }

      for invalid <- [
            [voice: "bad voice"],
            [voice: String.duplicate("x", 65)],
            [turn_control: "external"],
            [model: ctx.other],
            [language: "en-US"],
            [language: "en\n"],
            [input_sample_rate: 24_000],
            [response_start?: true],
            [backend_model: "gpt-5"]
          ] do
        assert {:error, _} = TwoWay.validate(offer, invalid)
      end
    end

    @tag id: id
    test "#{id} advertises the same Flow choices and keeps optional transcription hints distinct",
         ctx do
      assert {:ok, offer} = Offerings.resolve(:sts, "elevenlabs", ctx.id)
      assert %{default: "en", multiple: false, values: languages} = Offering.languages(offer)
      assert "pt-br" in languages and "yue" in languages
      assert Offering.hints(offer, ["en-US"]) == ["en"]

      input = %{
        provider: "elevenlabs",
        model: ctx.id,
        options: %{"voice" => "Private_voice-123"},
        languages: ["pt-br"]
      }

      assert {:ok, saved} = CapabilitySelection.new(input, :speech_to_speech, [])
      assert {:ok, public} = Offering.selection_options(offer, saved)

      assert public == [
               language: "pt-br",
               model: ctx.id,
               voice: "Private_voice-123",
               turn_control: "provider"
             ]

      assert {:error, _} = Offering.selection_options(offer, %{saved | languages: ["fr-ca"]})

      assert {:error, _} =
               CapabilitySelection.new(%{input | languages: ["fr-ca"]}, :speech_to_speech, [])

      assert {:ok, config} = Realtime.new([api_key: "fixture"] ++ public)

      assert Realtime.session(config)["audio"]["input"]["transcription"] == %{
               "language" => "pt-br"
             }
    end

    @tag :realtime_parity
    @tag id: id
    test "#{id} retains the direct protocol language grammar and private opening instructions",
         ctx do
      assert {:ok, %{language: "fr-ca"}} =
               Realtime.public_options(model: ctx.id, language: "fr-ca")

      options = [api_key: "fixture", model: ctx.id]

      activation = %SpeechToSpeechActivation{
        system_prompt: "private",
        opening: {:fixed, "Welcome"},
        tools: []
      }

      assert {:ok, {RealtimeSession, public}, private} =
               SpeechToSpeechRuntime.provider({RealtimeSession, options}, [], activation)

      assert public == [model: ctx.id, voice: "brian", turn_control: "provider"]

      assert private[:config].system_prompt ==
               RealtimeOpening.session_instructions("private", "Welcome")

      assert Realtime.session(private[:config])["audio"]["input"]["transcription"] == %{}
      refute inspect(private) =~ "private"
    end
  end
end
