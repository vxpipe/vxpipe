defmodule Vxpipe.CallEngine.Speech.STTOfferingsTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.Speech.{Models, Protocols, STTOffering, STTOfferings}
  alias Vxpipe.Providers.Deepgram.STTSession

  @host %{
    provider: :fixture_flux,
    protocols: [Protocols.Flux],
    encodings: [:linear16, :opus],
    controls: [:force_end_turn, :eager_end, :resume],
    max_hints: 2,
    vad: true
  }
  @defaults [
    protocol: Protocols.Flux,
    encodings: [:linear16],
    controls: [:force_end_turn],
    max_hints: 0,
    vad: true
  ]
  @english %{
    id: "deepgram/flux",
    model: Models.Flux,
    variant: :english,
    upstream: "@fixture/flux",
    default: true,
    settings: [controls: [], vad: false]
  }
  @multi %{
    id: "deepgram/flux-multi",
    model: Models.Flux,
    variant: :multi,
    upstream: "multi",
    default: false,
    settings: [max_hints: 1, encodings: [:opus, :linear16]]
  }
  @options [encoding: :linear16, sample_rate: 16_000]

  test "a recognition offering cannot be selected as an unrelated capability" do
    for kind <- [:speech_to_speech, :llm] do
      input = %{provider: "deepgram", model: "flux"}
      assert {:error, %{code: :invalid_flow}} = CapabilitySelection.new(input, kind, [])
    end
  end

  test "an unusable provider label cannot be advertised" do
    assert {:error, _} = STTOfferings.new(%{@host | provider: :"bad host"}, @defaults, [@english])
  end

  test "a model cannot re-enable a control or VAD forbidden by the host" do
    defaults = Keyword.merge(@defaults, controls: [], vad: false)

    for limits <- [%{@host | controls: []}, %{@host | vad: false}] do
      multi = %{@multi | settings: [controls: [:force_end_turn], vad: true]}
      assert {:error, _} = STTOfferings.new(limits, defaults, [@english, multi])
    end
  end

  for host <- [Vxpipe.CallEngine.Speech.CompatibleSTT, Vxpipe.CallEngine.Speech.SegmentSTT] do
    test "#{inspect(host)} does not advertise an English hint it rejects" do
      host = unquote(host)
      assert {:ok, [english | _]} = host.offerings()
      assert english.variant == :english
      assert STTOffering.selection_languages(english, host) == nil

      assert {:error, _} =
               STTOffering.selection_options(
                 english,
                 %{"encoding" => "linear16", "sample_rate" => 16_000},
                 ["en"],
                 false
               )
    end
  end

  test "a second stream host checks reconstructed options" do
    alias Vxpipe.CallEngine.Speech.RecognitionFixture
    assert {:ok, [offer]} = resolve([@english])
    selection = RecognitionFixture.selection("fixture_flux", @english.id)
    assert {:ok, _} = STTOffering.selection_options(offer, selection, [])

    for changed <- [
          %{selection | vad: true},
          %{selection | vad: "invalid"},
          %{selection | provider_options: %{"protocol" => "other"}}
        ] do
      assert {:error, _} = STTOffering.selection_options(offer, changed, [])
    end
  end

  test "a restricted offering shares the decoder without admitting unsupported controls or public Flows" do
    assert {:ok, catalog} = resolve([@english])
    assert [%{id: "deepgram/flux", default: true}] = STTOfferings.models(catalog)
    assert {:ok, offer} = STTOfferings.fetch(catalog, :stt, "fixture_flux", @english.id)
    assert offer.protocol == Protocols.Flux
    assert offer.upstream == "@fixture/flux"
    assert offer.controls == []
    refute offer.vad
    media = %{"encoding" => "linear16", "sample_rate" => 16_000}
    assert {:ok, _} = STTOffering.selection_options(offer, media, [], false)
    assert {:error, _} = STTOffering.selection_options(offer, media, [], true)

    assert {:error, _} =
             STTOffering.selection_options(offer, Map.put(media, "protocol", "other"), [], false)

    assert {:error, _} = STTOffering.configure(offer, [model: "other"] ++ @options)

    assert {:error, _} =
             STTOffering.configure(offer, [model: @english.id, model: @english.id] ++ @options)

    assert {:ok, descriptor} = STTOffering.configure(offer, @options)
    refute descriptor.turn_finalize?
    assert descriptor.usage_identity.provider == :fixture_flux
    assert descriptor.usage_identity.model == @english.id
    assert {:error, _} = STTOffering.configure(offer, Keyword.put(@options, :encoding, :opus))
    assert {:error, _} = STTOfferings.fetch(catalog, :tts, "fixture_flux", @english.id)
    assert {:error, _} = STTOfferings.fetch(catalog, :stt, "deepgram", @english.id)

    input = %{
      provider: "fixture_flux",
      model: @english.id,
      options: %{encoding: "linear16", sample_rate: 16_000}
    }

    assert {:error, _} = CapabilitySelection.new(input, :speech_to_text, [])
    assert {:error, _} = STTOfferings.installed("fixture_flux")
    assert {:ok, direct} = STTSession.configure([model: "flux-general-en"] ++ @options)
    assert direct.turn_finalize?
  end

  test "replacement is local, independent of order and bounded by the serving host" do
    for entries <- [[@english, @multi], [@multi, @english]] do
      assert {:ok, catalog} = resolve(entries)
      assert {:ok, multi} = STTOfferings.fetch(catalog, :stt, "fixture_flux", @multi.id)
      assert multi.controls == [:force_end_turn]
      assert multi.encodings == [:opus, :linear16]
      assert STTOffering.hints(multi, ["es", "en"]) == ["es"]
      assert STTOffering.hints(multi, ["en", "es"]) == ["en"]
      assert STTOffering.hints(multi, ["fi", "es"]) == ["es"]
      assert STTOffering.hints(multi, []) == []
      assert STTOffering.hints(multi, ["es-XX", "en"]) == ["es"]
      assert %{max_hints: 1, multiple: false} = STTOffering.languages(multi)
      assert {:ok, _} = STTOffering.configure(multi, [language_hints: ["es"]] ++ @options)

      assert {:error, _} =
               STTOffering.configure(multi, [language_hints: ["es", "en"]] ++ @options)

      assert {:ok, english} = STTOfferings.fetch(catalog, :stt, "fixture_flux", @english.id)
      assert STTOffering.hints(english, ["en"]) == []
      assert {:error, _} = STTOffering.configure(english, [language_hints: ["en"]] ++ @options)
    end
  end

  test "declarations reject ambiguous keys, defaults, unsupported features and private data" do
    for entries <- [
          [],
          [@english, @english],
          [@multi],
          [@english, %{@multi | default: true}],
          [%{@english | variant: :unknown}],
          [Map.put(@english, :provider, :other)]
        ] do
      assert {:error, _} = resolve(entries)
    end

    for settings <- [
          [max_hints: 3],
          [max_hints: -1],
          [encodings: []],
          [encodings: [:mp3]],
          [controls: [], vad: true],
          [controls: [:pause]],
          [vad: nil],
          [vad: false, vad: true],
          [api_key: "fixture"],
          [identity: "other"],
          [protocol: String],
          [unknown: :value]
        ] do
      assert {:error, _} = resolve([@english, %{@multi | settings: settings}])
    end

    assert {:error, _} =
             STTOfferings.new(
               %{@host | protocols: [String]},
               Keyword.put(@defaults, :protocol, String),
               [@english]
             )

    assert {:error, _} =
             STTOfferings.new(%{@host | encodings: [:linear16]}, @defaults, [@english, @multi])

    assert {:error, _} = STTOfferings.new(@host, Keyword.delete(@defaults, :protocol), [@english])
  end

  defp resolve(entries), do: STTOfferings.new(@host, @defaults, entries)
end
