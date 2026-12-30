defmodule Vxpipe.CallEngine.Speech.TurnDetectionOfferingsTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.PlanStartup.SpeechProviderResolution
  alias Vxpipe.CallEngine.Speech.{Models, Offerings, Offering, ConversationLanguages}
  alias Vxpipe.CallEngine.{SpeechToTextRuntime, TestTenantCredentialSource}
  alias Vxpipe.Providers.{AssemblyAI, Inworld, Sarvam}

  @assembly "assemblyai-stt-3-7-realtime-agent"
  @inworld "inworld/inworld-stt-1"
  @saaras "saaras:v4"
  @prefs ~w(cmn-Hans en-US hi es)

  for {provider, id, model, languages} <- [
        {"assemblyai", @assembly, Models.AssemblyAIRealtimeAgent, ~w(zh en hi es)},
        {"inworld", @inworld, Models.InworldSTT, ["zh"]},
        {"sarvam", @saaras, Models.Saaras, ["hi-IN"]}
      ],
      vad <- [false, true] do
    test "#{id} pins supported hints and uses #{if vad, do: "manual", else: "automatic"} endpointing" do
      provider = unquote(provider)
      id = unquote(id)
      vad = unquote(vad)
      languages = unquote(languages)
      assert {:ok, offer} = Offerings.resolve(:stt, provider, id)
      assert offer.model == unquote(model)
      assert offer.default
      assert ConversationLanguages.resolve(@prefs, :stt, provider, id) == languages
      assert {:error, _} = select(provider, id, languages ++ ["es"], vad)
      assert {:ok, selection} = select(provider, id, languages, vad)
      assert {:ok, public} = Offering.selection_options(offer, selection)
      assert {:ok, descriptor} = offer.session.configure(public)
      assert descriptor.turn_finalize? == vad
      assert descriptor.finite_input?
      assert descriptor.usage_identity.provider == offer.provider
      assert descriptor.usage_identity.model == id
      assert {:ok, prepared, settings} = prepare(selection)
      assert {:ok, {session, ^public}, private} = SpeechToTextRuntime.provider(prepared, settings)
      assert offer.session == session
      assert private[:speech_binding].descriptor == descriptor

      assert {:error, _} =
               SpeechToTextRuntime.provider(prepared, Keyword.delete(settings, :speech_binding))

      assert_wire(private[:config], descriptor, languages, vad)
      assert {:error, _} = offer.session.configure(Keyword.put(public, :sample_rate, 16_000.0))
      assert {:error, _} = offer.session.configure(Keyword.put(public, :model, id <> "_other"))

      assert {:error, _} =
               Offering.selection_options(offer, %{
                 selection
                 | options: %{"turn_detection" => "manual"}
               })
    end
  end

  test "AssemblyAI selects the saved region, falls back to US only when omitted, and binds it" do
    assert {:ok, selection} = select("assemblyai", @assembly, [], false)
    assert {:ok, {session, us}, settings} = prepare(selection)
    assert {:ok, {^session, eu}, _} = prepare(selection, %{"region" => "eu"})
    assert URI.parse(us.endpoint).host == "streaming.us.assemblyai.com"
    assert URI.parse(eu.endpoint).host == "streaming.eu.assemblyai.com"

    assert {:error, _} =
             SpeechToTextRuntime.provider({session, %{us | endpoint: eu.endpoint}}, settings)

    assert {:error, _} = prepare(selection, %{"region" => "other"})
    refute Map.has_key?(query(us), "language_codes")
  end

  test "the Indian locale rule maps a bare code without treating a different region as Indian" do
    assert {:ok, offer} = Offerings.resolve(:stt, "sarvam", @saaras)
    assert Offering.hints(offer, ["en-US", "en-GB"]) == []
    assert Offering.hints(offer, ["en"]) == ["en-IN"]
    assert Offering.hints(offer, ["pa-IN", "hi"]) == ["pa-IN"]
    assert {:error, _} = select("sarvam", @saaras, ["hi"], false)
  end

  defp assert_wire(%AssemblyAI.STT{} = config, descriptor, languages, vad) do
    assert descriptor.readiness == :provider_acknowledged
    assert descriptor.endpointing == :provider_semantic
    assert config.mode == mode(vad)
    assert query(config)["speech_model"] == @assembly
    assert JSON.decode!(query(config)["language_codes"]) == languages
    assert query(config)["mode"] == if(vad, do: "manual", else: nil)
  end

  defp assert_wire(%Inworld.STT{} = config, descriptor, languages, vad) do
    assert descriptor.readiness == :initialized
    assert descriptor.endpointing == if(vad, do: :local_gap, else: :provider_semantic)
    assert config.turn_detection == mode(vad)
    setup = JSON.decode!(Inworld.STT.setup(config))["transcribeConfig"]
    assert setup["modelId"] == @inworld
    assert [setup["language"]] == languages
    assert setup["inworldSttV1Config"] == if(vad, do: %{"vadThreshold" => 0}, else: nil)
  end

  defp assert_wire(%Sarvam.STT{} = config, descriptor, languages, vad) do
    assert descriptor.readiness == :provider_acknowledged
    assert descriptor.endpointing == if(vad, do: :local_gap, else: :provider_semantic)
    assert config.turn_detection == mode(vad)
    assert query(config)["model"] == @saaras
    assert [query(config)["language_code"]] == languages
    assert query(config)["endpointing"] == if(vad, do: "manual", else: "vad")
  end

  defp mode(true), do: :manual
  defp mode(false), do: :automatic

  defp query(%protocol{} = config),
    do:
      config
      |> protocol.connection_options()
      |> Map.fetch!(:url)
      |> URI.parse()
      |> Map.fetch!(:query)
      |> URI.decode_query()

  defp select(provider, id, languages, vad) do
    CapabilitySelection.new(
      %{provider: provider, model: id, languages: languages, vad: vad},
      :speech_to_text,
      []
    )
  end

  defp prepare(selection, extra \\ %{}) do
    entries = %{{"one", selection.provider, "default"} => Map.put(extra, "api_key", "offline")}
    options = [credential_source: {TestTenantCredentialSource, {self(), entries}}]
    SpeechProviderResolution.resolve_provider(selection, "one", options, :speech_to_text)
  end
end
