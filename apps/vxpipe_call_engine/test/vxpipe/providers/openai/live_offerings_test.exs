defmodule Vxpipe.Providers.OpenAI.LiveOfferingsTest do
  use ExUnit.Case, async: true
  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.Speech.{Offering, Offerings, TwoWay}
  alias Vxpipe.CallEngine.VoiceCatalog.NamedVoices
  alias Vxpipe.Providers.OpenAI.{GPTLive, GPTLiveSession}

  @versions [
    {"gpt-live-1.2", :live_1_2, "gpt-6-luna"},
    {"gpt-live-1.1", :live_1_1, "gpt-6-luna"},
    {"gpt-live-1", :live_1, "gpt-5"}
  ]

  test "catalog, direct defaults and saved pins select one voice model" do
    assert {:ok, offers} = Offerings.installed(:sts, "openai")
    assert Enum.map(offers, & &1.id) == Enum.map(@versions, &elem(&1, 0))
    assert [%{id: "gpt-live-1.2"}] = Enum.filter(offers, & &1.default)

    assert {:ok, %{model: "gpt-live-1.2", backend_model: "gpt-6-luna"}} =
             GPTLive.new(api_key: "fixture")

    assert {:error, _} = Offerings.resolve(:sts, "openai", "gpt-live-1.3")
    assert {:error, _} = GPTLiveSession.configure(model: "gpt-live-1.3")
    assert {:error, _} = GPTLiveSession.configure(model: "gpt-live-1", model: "gpt-live-1.1")
  end

  for {id, variant, backend} <- @versions do
    @tag id: id, variant: variant, backend: backend
    test "#{id} keeps delegated settings, audio and fragment evidence on the selected version",
         ctx do
      assert {:ok, offer} = Offerings.resolve(:sts, "openai", ctx.id)
      assert offer.model == Vxpipe.CallEngine.Speech.Models.GPTLive
      assert offer.variant == ctx.variant
      assert offer.session == GPTLiveSession and offer.protocol == GPTLive
      assert offer.rules.reasoning == :delegated and offer.rules.backend_default == ctx.backend
      assert GPTLive.default_backend(ctx.id) == ctx.backend
      assert offer.rules.timing == :fragment
      assert TwoWay.voice_catalog(offer) == NamedVoices
      assert length(offer.rules.voice_names) == 38
      assert "marin" in offer.rules.voice_names
      assert TwoWay.accepts_notices?(offer)

      for {options, backend} <- [
            {%{}, ctx.backend},
            {%{"backend_model" => "gpt-custom.3"}, "gpt-custom.3"}
          ] do
        assert {:ok, selection} =
                 CapabilitySelection.new(
                   %{provider: "openai", model: ctx.id, options: options},
                   :speech_to_speech,
                   []
                 )

        assert {:ok, public} = Offering.selection_options(offer, selection)
        assert public == [model: ctx.id, voice: "marin", backend_model: backend]
        assert {:ok, descriptor} = GPTLiveSession.configure(public)

        assert descriptor.settings == %{
                 model: ctx.id,
                 voice: "marin",
                 backend_model: backend,
                 input_sample_rate: 24_000,
                 output_sample_rate: 24_000
               }

        assert descriptor.input_format.sample_rate == 24_000 and
                 descriptor.format.sample_rate == 24_000

        assert descriptor.turn_control_supported == ["provider"]
        assert descriptor.barge_in == :provider and descriptor.hold == :mute

        assert descriptor.output_shape == :continuous and
                 descriptor.output_settlement == :transcript_end

        assert descriptor.continuity == :history_reseed and descriptor.output_timing == :fragment
        refute descriptor.tool_cancellation?

        assert descriptor.usage_identity == %{
                 provider: :openai,
                 model: ctx.id,
                 provenance: :provider_reported
               }

        assert {:ok, config} = GPTLive.new([api_key: "fixture"] ++ public)
        start = GPTLive.start(config, [])["session"]
        assert start["model"] == ctx.id
        assert start["delegation"]["responses"]["model"] == backend
        assert start["audio"]["output"]["voice"] == "marin"
        assert start["audio"]["format"] == %{"type" => "audio/pcm", "rate" => 24_000}
      end
    end

    @tag id: id
    test "#{id} cannot acquire a sibling identity, foreign language, altered media or external controls",
         ctx do
      assert {:ok, offer} = Offerings.resolve(:sts, "openai", ctx.id)

      for invalid <- [
            [voice: "not a voice"],
            [voice: String.duplicate("x", 65)],
            [language: "en-US"],
            [language: nil],
            [turn_control: "provider"],
            [turn_control: "external"],
            [input_sample_rate: 24_000.0],
            [output_sample_rate: 16_000],
            [backend_model: "spaces here"],
            [backend_model: nil],
            [backend_model: String.duplicate("a", 129)],
            [tools: []],
            [response_start?: true]
          ] do
        assert {:error, _} = GPTLiveSession.configure([model: ctx.id] ++ invalid)
      end

      for {sibling, _, _} <- @versions, sibling != ctx.id do
        assert {:error, _} = TwoWay.validate(offer, model: sibling)
      end
    end
  end
end
