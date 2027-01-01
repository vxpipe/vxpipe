defmodule Vxpipe.CallEngine.Speech.RequestSynthesisHostsTest do
  use ExUnit.Case, async: true
  alias Vxpipe.CallEngine.Flow.CapabilitySelection

  alias Vxpipe.CallEngine.Speech.{
    AlternateSynthesis,
    Audio,
    CapabilityTree,
    Event,
    NativeBinding,
    Offering,
    Offerings,
    Session
  }

  alias Vxpipe.CallEngine.{RoomRegistry, TestTenantCredentialSource, TextToSpeechRuntime}
  alias Vxpipe.Providers.Registry, as: Providers

  @external_resource Path.expand("../../../fixtures/speech/installed.json", __DIR__)
  @choices for row <- @external_resource |> File.read!() |> JSON.decode!(),
               row["capability"] == "tts",
               row["provider"] in ~w(google zenmux fish_audio sarvam minimax inworld assemblyai mistral cartesia rime morse_code_api morse_code),
               row["model"] != "sonic-3.6-2026-08-27",
               do: {row["provider"], row["model"]}

  test "a second host serves request and context models without joining the installed catalog" do
    assert {:ok, direct} = AlternateSynthesis.offerings()
    assert {:ok, reversed} = AlternateSynthesis.offerings(:reverse)
    assert reversed == Enum.reverse(direct)
    assert length(direct) == length(@choices)
    refute Map.has_key?(Providers.catalog(), "guest")

    for order <- [direct, reversed] do
      resolved =
        order
        |> Task.async_stream(
          fn offer ->
            assert {:ok, {AlternateSynthesis, public}, private, descriptor} = prepare(offer)
            assert private[:speech_binding].offer == offer
            assert public[:model] == offer.id
            assert descriptor.usage_identity.provider == :guest
            assert descriptor.usage_identity.model == offer.id
            {offer.id, offer.default}
          end,
          timeout: 5000
        )
        |> Enum.map(fn {:ok, result} -> result end)

      assert resolved == Enum.map(order, &{&1.id, &1.id == "guest-gemini-3.1-flash-tts-preview"})
    end
  end

  for {host, model} <- @choices do
    @tag host: host, model: model
    test "#{host} #{model} keeps its variant while the second host owns credentials, protocol and upstream ID",
         ctx do
      assert {:ok, original} = Offerings.resolve(:tts, ctx.host, ctx.model)
      offer = guest(if(ctx.host in ["cartesia", "google"], do: ctx.model, else: ctx.host))
      assert offer.model == original.model
      assert offer.variant == original.variant
      refute offer.protocol == original.protocol
      check_voices(offer, original, ctx.host)
      assert {:error, _} = Offerings.resolve(:tts, "guest", offer.id)
      assert {:error, _} = prepare(offer, %{options: %{"protocol" => "other"}})
      assert {:error, _} = prepare(offer, %{languages: ["unknown"]})
      refute_received {:tenant_credential_resolved, _, _, _}

      assert {:ok, _} = Registry.register(RoomRegistry, {AlternateSynthesis, offer.id}, nil)
      tree = start_supervised!({CapabilityTree, owner: self()})
      assert {:ok, {AlternateSynthesis, public}, private, descriptor} = prepare(offer)
      assert descriptor.format.sample_rate == original.rules.sample_rate
      assert offer.rules.timing == original.rules.timing
      assert_received {:tenant_credential_resolved, "tenant", "guest", "default"}

      assert {:ok, session, :starting} =
               Session.start(CapabilityTree.scope(tree),
                 provider: AlternateSynthesis,
                 options: public,
                 private: private,
                 usage: true
               )

      assert %Event{readiness: :initialized} = event(session, :ready)
      pid = Session.provider(session)
      ref = Process.monitor(pid)
      assert speak(session, ctx, offer, "First") != speak(session, ctx, offer, "Second")
      assert :ok = Session.close(session)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000
      assert {:ok, ^original} = Offerings.resolve(:tts, ctx.host, ctx.model)
    end
  end

  test "the alternate Coda speaker narrows preferences and keeps estimated timing" do
    offer = guest("rime")
    assert {:ok, direct} = Offerings.resolve(:tts, "rime", "coda")
    assert Offering.hints(direct, ["es-MX", "en-US"]) == ["en"]
    assert Offering.hints(offer, ["es-MX", "en-US"]) == ["es"]
    assert Offering.hints(offer, ["es-MX", "en-US"], %{"speaker" => "astra"}) == ["en"]
    assert {:ok, {AlternateSynthesis, public}, _, descriptor} = prepare(offer)
    assert public[:speaker] == "abril"
    assert descriptor.usage_identity.provenance == :locally_measured
    assert {:error, _} = prepare(offer, %{options: %{"voice" => "astra"}})
  end

  test "a text-driven direct session can use an explicit language on a second protocol" do
    offer = guest("mistral")
    assert {:ok, {AlternateSynthesis, public}, _, _} = prepare(offer, %{languages: ["fr"]})
    assert public[:language] == "fr"
    assert {:ok, direct} = Offerings.resolve(:tts, "mistral", "voxtral-mini-tts-3-0")
    assert direct.protocol.speech_protocol().language_source == :input_text
    assert {:error, _} = direct.protocol.public_options(language: "fr")
  end

  test "a single offering limits rates while a sibling keeps both and the direct source is unchanged" do
    fish = guest("fish_audio")
    sarvam = guest("sarvam")
    pin = %{options: %{"sample_rate" => 24_000}}
    assert {:error, _} = prepare(fish, pin)
    refute_received {:tenant_credential_resolved, _, _, _}
    assert {:ok, _, _, %{format: %{sample_rate: 24_000}}} = prepare(sarvam, pin)
    assert {:ok, original} = Offerings.resolve(:tts, "fish_audio", "s2.1-pro")
    assert original.rules.sample_rates == [16_000, 24_000]
    assert Offering.hints(fish, ["cmn-CN", "es-MX"]) == ["zh-CN"]
    assert Offering.hints(sarvam, ["hi"]) == ["hi-IN"]
    assert Offering.hints(guest("gemini-3.1-flash-tts-preview"), ["en-US"]) == ["en-US"]
    assert Offering.hints(guest("zenmux"), ["en-US"]) == []
  end

  test "a second host for the local encoder uses adjustable tones without a voice" do
    offer = guest("morse_code")
    tuned = %{options: %{"frequency_hz" => 600, "unit_duration_ms" => 80}}
    assert {:ok, {AlternateSynthesis, public}, _, descriptor} = prepare(offer, tuned)
    assert public[:frequency_hz] == 600
    assert public[:unit_duration_ms] == 80
    assert descriptor.settings.config.frequency_hz == 600
    assert descriptor.settings.config.unit_duration_ms == 80
    assert descriptor.format.sample_rate == 16_000
    assert {:error, _} = prepare(offer, %{options: %{"sample_rate" => 24_000}})
    assert {:error, _} = prepare(offer, %{options: %{"voice" => "morse"}})
  end

  defp check_voices(offer, _, "morse_code") do
    assert offer.protocol.speech_protocol().voice_catalog == :none
    assert Enum.find(AlternateSynthesis.models(), &(&1.id == offer.id)).voices == nil
  end

  defp check_voices(offer, original, host) do
    catalog = offer.protocol.speech_protocol().voice_catalog
    assert {:ok, default} = catalog.get(%{model: offer.id}, offer.rules.voice_default, nil, [])
    assert default.id == if(host == "rime", do: "abril", else: original.rules.voice_default)
    assert {:ok, nil} = catalog.get(%{model: offer.id}, "unknown", nil, [])
  end

  defp speak(session, ctx, offer, text) do
    assert {:ok, %{ref: request} = handle} = Session.speak(session, text)
    assert %Event{request_ref: ^request} = event(session, :input_submitted)
    wire_id = "guest/" <> ctx.model
    assert_receive {:guest_synthesis, ^wire_id, ^text, :credential_matched}, 1000

    assert_receive {:vxpipe_speech_audio,
                    %Audio{request_ref: ^request, payload: <<1, 0>>} = audio},
                   1000

    assert audio.usage.usage_identity.model == offer.id
    assert audio.usage.usage_identity.provider == :guest
    assert audio.usage.input_characters == String.length(text)
    assert :ok = Session.validate_audio(session, audio)
    assert :ok = Session.ack_audio(session, audio)
    assert %Event{request_ref: ^request} = event(session, :completed)

    case ctx.host do
      "rime" ->
        assert_receive {:vxpipe_tts_timing, ^session, ^request,
                        {:estimated_word, [{^text, 0, 1}]}},
                       1000

      host when host in ["minimax", "assemblyai", "inworld", "cartesia"] ->
        assert_receive {:vxpipe_tts_timing, ^session, ^request, {:word, [{^text, 0, 1}]}}, 1000

      _ ->
        refute_received {:vxpipe_tts_timing, ^session, ^request, _}
    end

    assert :ok = Session.settle_output(session, handle, 1)
    request
  end

  defp event(session, kind) do
    assert_receive {:vxpipe_speech, %Event{session: ^session, kind: ^kind} = event}, 1000
    assert :ok = Session.ack(session, event)
    event
  end

  defp guest(provider) do
    assert {:ok, entries} = AlternateSynthesis.offerings()
    assert {:ok, offer} = Offerings.fetch(entries, :tts, "guest", "guest-" <> provider)
    offer
  end

  defp prepare(offer, overrides \\ %{}) do
    selection = %CapabilitySelection{
      provider: "guest",
      model: offer.id,
      kind: :text_to_speech,
      credential_name: "default",
      options:
        if(offer.rules.voice_required?, do: %{"voice" => offer.rules.voice_default}, else: %{}),
      provider_options: %{}
    }

    bindings = %{{"tenant", "guest", "default"} => %{"api_key" => "offline-" <> offer.id}}
    source = {TestTenantCredentialSource, {self(), bindings}}

    with {:ok, selected, settings} <-
           NativeBinding.resolve(offer, Map.merge(selection, overrides), "tenant",
             credential_source: source
           ),
         do: TextToSpeechRuntime.provider(selected, settings)
  end
end
