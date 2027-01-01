defmodule Vxpipe.CallEngine.Speech.SocketRequestSynthesisTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.CapabilityCatalog

  alias Vxpipe.CallEngine.Speech.{
    ConversationLanguages,
    ModelLanguages,
    Models,
    Offering,
    Offerings,
    Synthesis
  }

  alias Vxpipe.Providers.{FishAudio, Sarvam}

  @fish "s2.1-pro"
  @fish_voice "9a9cf47702da476aa4629e2506d4a857"
  @bulbul "bulbul:v4-flash"
  @sarvam_voice "shubh_enhi_ads"
  @choices [
    {"fish_audio", @fish, Models.FishS2, :pro_2_1, FishAudio.TTS, FishAudio.Voices, @fish_voice,
     "es-MX"},
    {"sarvam", @bulbul, Models.Bulbul, :flash_v4, Sarvam.TTS, Sarvam.Voices, @sarvam_voice,
     "or-IN"}
  ]

  for {host, id, model, variant, protocol, voices, default, code} <- @choices do
    describe "#{host} #{id}" do
      @describetag host: host,
                   id: id,
                   model: model,
                   variant: variant,
                   protocol: protocol,
                   voices: voices,
                   default: default,
                   code: code

      test "retains its selected voice, optional rate and explicit language at the public boundary",
           ctx do
        assert {:ok, offer} = Offerings.resolve(:tts, ctx.host, ctx.id)
        assert offer.model == ctx.model
        assert offer.variant == ctx.variant
        assert offer.protocol == ctx.protocol
        assert offer.rules.sample_rates == [16_000, 24_000]
        assert offer.protocol.speech_protocol().voice_catalog == ctx.voices
        assert offer.rules.timing == :untimed_socket

        assert {:ok, default} = selection(ctx, [], %{})
        assert {:ok, public} = CapabilityCatalog.speech_options(default)
        assert public == [model: ctx.id, voice: ctx.default, sample_rate: 16_000]
        assert {:ok, descriptor} = offer.session.configure(public)
        assert descriptor.format.sample_rate == 16_000
        assert descriptor.usage_identity.model == ctx.id

        assert {:ok, chosen} = selection(ctx, [ctx.code], %{sample_rate: 24_000})
        assert {:ok, result} = CapabilityCatalog.speech_options(chosen)

        assert result == [
                 language: ctx.code,
                 model: ctx.id,
                 voice: ctx.default,
                 sample_rate: 24_000
               ]

        assert {:ok, config} = offer.protocol.new([api_key: "offline"] ++ result)
        assert offer.protocol.settings(config) == result
        assert {:ok, other} = offer.session.configure(result)
        assert other.format.sample_rate == 24_000
        refute descriptor.cache_identity == other.cache_identity
        assert {:error, _} = offer.protocol.new(api_key: "one", api_key: "two")
        assert {:error, _} = selection(ctx, [], %{voice: "invalid"})
        assert {:error, _} = selection(ctx, [], %{sample_rate: 48_000})
        assert {:error, _} = selection(ctx, ["xx-YY"], %{})
        assert {:error, _} = selection(ctx, [ctx.code, ctx.code], %{})
        assert {:error, _} = CapabilityCatalog.adapter(%{chosen | model: ctx.id <> "-alt"})
      end

      test "a declaration narrows the rate without changing the original", ctx do
        assert {:ok, original} = Offerings.resolve(:tts, ctx.host, ctx.id)
        copy = Offering.entry("limited", ctx.model, ctx.variant, true, sample_rates: [16_000])
        assert {:ok, [limited]} = Offering.direct(:tts, :fixture, ctx.protocol, [copy])
        assert {:error, _} = Synthesis.validate(limited, sample_rate: 24_000)
        assert {:ok, _} = Synthesis.validate(original, sample_rate: 24_000)
        assert {:error, _} = Offerings.resolve(:tts, "fixture", "limited")
      end
    end
  end

  test "a mandatory language cannot be narrowed away or silently changed to nil" do
    assert {:ok, offer} = Offerings.resolve(:tts, "sarvam", @bulbul)
    assert {:ok, %{language: "en-IN"}} = offer.protocol.public_options([])
    assert {:error, _} = offer.protocol.public_options(language: nil)
    invalid = Offering.entry("guest", offer.model, offer.variant, true, languages: ["or-IN"])
    assert {:error, _} = Offering.direct(:tts, :guest, offer.protocol, [invalid])

    assert {:ok, config} = offer.protocol.new(api_key: "offline", language: "or-IN")

    assert %{data: %{language_code: "od-IN", speaker: @sarvam_voice}} =
             offer.protocol.configuration(config)

    assert [%{type: "text"}, %{type: "flush"}] = offer.protocol.frames("Hello")

    assert URI.decode_query(URI.parse(offer.protocol.connection_options(config).url).query)[
             "model"
           ] == @bulbul
  end

  test "Fish omits language when absent, and the Realtime catalog keeps its language choices" do
    assert {:ok, offer} = Offerings.resolve(:tts, "fish_audio", @fish)
    assert {:ok, config} = offer.protocol.new(api_key: "offline")

    assert [%{request: request}, %{event: "text"}, %{event: "flush"}] =
             offer.protocol.messages(config, "Hola")

    refute Map.has_key?(request, :language)
    assert request.reference_id == @fish_voice

    assert ModelLanguages.descriptor(:sts, "fish_audio", "realtime-1-mini") ==
             ModelLanguages.descriptor(:tts, "fish_audio", @fish)
  end

  for {host, id, cases} <- [
        {"fish_audio", @fish,
         [
           {["cmn-CN", "es-MX"], ["zh-CN"]},
           {["cmn"], ["zh"]},
           {["en-SG"], []},
           {["en-SG", "es-MX"], ["es-MX"]},
           {[], []}
         ]},
        {"sarvam", @bulbul,
         [
           {["hi", "or-IN"], ["hi-IN"]},
           {["or"], ["or-IN"]},
           {["zh-Hant"], ["en-IN"]},
           {[], ["en-IN"]},
           {nil, ["en-IN"]}
         ]}
      ] do
    test "#{host} carries its exact language preferences and fallback to a second host" do
      host = unquote(host)
      id = unquote(id)
      assert {:ok, offer} = Offerings.resolve(:tts, host, id)
      copy = Offering.entry("guest", offer.model, offer.variant, true)
      assert {:ok, [guest]} = Offering.direct(:tts, :fixture, offer.protocol, [copy])

      for {preferences, expected} <- unquote(Macro.escape(cases)) do
        assert ConversationLanguages.resolve(preferences, :tts, host, id) == expected
        assert Offering.hints(offer, preferences) == expected
        assert Offering.hints(guest, preferences) == expected
      end
    end
  end

  test "the selected Bulbul voice still previews through the Sarvam account" do
    alias Vxpipe.CallEngine.VoiceCatalog
    scope = %{provider: "sarvam", capability: "text_to_speech", model: @bulbul}
    payload = %{"api_key" => "offline-preview"}

    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.host == "api.sarvam.ai"
      assert conn.request_path == "/text-to-speech"
      assert Plug.Conn.get_req_header(conn, "api-subscription-key") == ["offline-preview"]
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      assert %{"model" => @bulbul, "speaker" => @sarvam_voice, "language_code" => "en-IN"} =
               JSON.decode!(body)

      Req.Test.json(conn, %{"audios" => [Base.encode64("sample")]})
    end)

    assert {:ok, "sample"} =
             VoiceCatalog.preview(scope, @sarvam_voice, payload, plug: {Req.Test, __MODULE__})

    assert {:error, :voice_not_found} =
             VoiceCatalog.preview(scope, "unknown", payload, plug: {Req.Test, __MODULE__})
  end

  test "preferences are filtered per model regardless of resolution order" do
    resolve = fn {host, id, _, _, _, _, _, _} ->
      {host, ConversationLanguages.resolve(["or-IN", "es-MX"], :tts, host, id)}
    end

    for choices <- [@choices, Enum.reverse(@choices)] do
      expected = %{"fish_audio" => ["es-MX"], "sarvam" => ["or-IN"]}
      assert Map.new(choices, resolve) == expected

      assert choices
             |> Task.async_stream(resolve, timeout: 5000)
             |> Map.new(fn {:ok, pair} -> pair end) == expected
    end
  end

  defp selection(ctx, languages, options) do
    input = %{provider: ctx.host, model: ctx.id, options: options, languages: languages}
    CapabilitySelection.new(input, :text_to_speech, [])
  end
end
