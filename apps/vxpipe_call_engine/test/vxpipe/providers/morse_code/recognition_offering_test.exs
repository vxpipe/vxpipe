defmodule Vxpipe.Providers.MorseCode.RecognitionOfferingTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.PlanStartup.SpeechProviderResolution
  alias Vxpipe.CallEngine.Speech.{ConversationalSTT, Models, Offering, Offerings}
  alias Vxpipe.CallEngine.SpeechToTextRuntime
  alias Vxpipe.Providers.MorseCode.STTSession

  test "Morse recognition variants keep different protocols and limits" do
    assert {:ok, local} = Offerings.resolve(:stt, "morse_code", "morse")
    assert {:ok, hosted} = Offerings.resolve(:stt, "morse_code_api", "morse_stt_v1")
    assert local.model == Models.MorseSTT and hosted.model == Models.MorseSTT
    assert local.variant == :local and hosted.variant == :v1
    assert local.session == STTSession
    assert local.protocol != hosted.protocol
    assert local.protocol.speech_protocol().transport == :local
    assert local.rules.controls == [:finite_input]
    assert Offering.languages(local) == nil
    assert Offering.hints(local, ["en"]) == []

    for {provider, id} <- [
          {"morse_code", "morse_stt_v1"},
          {"morse_code_api", "morse"},
          {"morse_code", "morse-duplex"},
          {"morse", "morse"}
        ] do
      assert {:error, _} = Offerings.resolve(:stt, provider, id)
    end

    for {provider, protocol, variant} <- [
          {:morse_code_api, local.protocol, :local},
          {:morse_code, local.protocol, :v1},
          {:morse_code_api, hosted.protocol, :local}
        ] do
      ref = Offering.entry(local.id, local.model, variant, true, vad: false)
      assert {:error, _} = Offering.direct(:stt, provider, protocol, [ref])
    end
  end

  for vad <- [true, false] do
    test "local timing and media survive preparation with VAD #{vad} and no credentials" do
      vad = unquote(vad)

      for rate <- [8_000, 16_000, 24_000, 48_000] do
        timing = %{unit_duration_ms: 80, sample_rate: rate, frequency_hz: 600}
        assert {:ok, selection} = select(%{options: timing, vad: vad})
        assert {:ok, {STTSession, public} = selected, settings} = prepare(selection)
        refute Keyword.has_key?(settings, :credential_identity)
        assert {:ok, ^selected, []} = SpeechToTextRuntime.provider(selected, settings)
        assert {:ok, descriptor} = STTSession.configure(public)
        assert descriptor.settings.unit_duration_ms == 80
        assert descriptor.settings.frequency_hz == 600
        assert descriptor.format.sample_rate == rate
        assert descriptor.readiness == :initialized
        assert descriptor.speech_start?
        assert descriptor.finite_input?

        assert descriptor.usage_identity == %{
                 provider: :morse_code,
                 model: :morse_code,
                 provenance: :locally_measured
               }

        assert {:ok, {ConversationalSTT, options}, _} =
                 SpeechToTextRuntime.conversation(selection, selected, [])

        assert {:ok, conversation} = ConversationalSTT.configure(options)
        assert conversation.settings.vad == vad
        assert conversation.endpointing == unquote(if(vad, do: :local_gap, else: :provider_gap))
      end
    end
  end

  test "the local offering cannot acquire a credential or transport from a caller" do
    assert {:ok, selection} = select(%{})
    assert {:error, _} = prepare(%{selection | credential_name: "saved"})
    assert {:error, _} = prepare(%{selection | model: "morse_stt_v1"})

    assert {:error, _} =
             prepare(selection,
               speech_to_text: [providers: %{STTSession => [wire_module: __MODULE__]}]
             )

    assert {:error, _} =
             SpeechToTextRuntime.provider({Vxpipe.Providers.MorseCode.Remote.STTSession, []}, [])

    for field <- [:wire_module, :transport, :credential_identity, :speech_binding, :config] do
      assert {:error, _} = SpeechToTextRuntime.provider({STTSession, []}, [{field, __MODULE__}])
    end

    for input <- [
          %{languages: ["en"]},
          %{options: %{base_url: "local"}},
          %{options: %{sample_rate: 44_100}},
          %{options: %{unit_duration_ms: 1}},
          %{options: %{encoding: "linear16"}}
        ] do
      assert {:error, _} = select(input)
    end
  end

  test "both the public adapter and direct local session accept only media ingress" do
    alias Vxpipe.CallEngine.Provider.MorseCodeSTT.Session, as: Decoder
    alias Vxpipe.CallEngine.SpeechRuntimeOptions

    for module <- [STTSession, Decoder] do
      runtime = [providers: %{module => [media_ingress: [maximum_bytes: 4096]]}]

      assert {:ok, [media_ingress: [maximum_bytes: 4096]]} =
               SpeechRuntimeOptions.resolve(runtime, module, :speech_to_text)

      injected = [providers: %{module => [wire_options: []]}]
      assert {:error, _} = SpeechRuntimeOptions.resolve(injected, module, :speech_to_text)
      assert {:ok, {^module, []}, []} = SpeechToTextRuntime.provider({module, []}, [])
    end
  end

  test "a declaration narrows the sample rates without widening the model or the other host" do
    assert {:ok, local} = Offerings.resolve(:stt, "morse_code", "morse")
    assert {:ok, hosted} = Offerings.resolve(:stt, "morse_code_api", "morse_stt_v1")
    assert {:ok, selection} = select(%{options: %{sample_rate: 48_000}})
    assert {:ok, [limited]} = with_rates(local, [8_000, 16_000])
    assert {:error, _} = Offering.selection_options(limited, selection)
    assert {:ok, _} = Offering.selection_options(local, selection)
    assert {:ok, _} = Offering.selection_options(limited, %{selection | options: %{}})
    assert {:error, _} = with_rates(hosted, [16_000, 48_000])
    assert {:error, _} = with_rates(local, [])
    assert {:error, _} = with_rates(local, [96_000])

    refute Vxpipe.CallEngine.Speech.Recognition.compatible?(
             local.rules,
             Map.put(local.protocol.speech_protocol(), :sample_rates, [16_000])
           )
  end

  # A trusted protocol with a malformed rate declaration must fail before binding.
  def speech_protocol,
    do: %{Vxpipe.Providers.MorseCode.STT.speech_protocol() | sample_rates: 16_000}

  defdelegate new(options), to: Vxpipe.Providers.MorseCode.STT
  defdelegate settings(public), to: Vxpipe.Providers.MorseCode.STT

  test "an invalid protocol declaration cannot crash resolution" do
    entry = Offering.entry("morse", Models.MorseSTT, :local, true, vad: false)
    assert {:error, :invalid_offering} = Offering.direct(:stt, :morse_code, __MODULE__, [entry])
  end

  test "a protocol requires a nonempty list of distinct positive sample rates" do
    alias Vxpipe.CallEngine.Speech.Recognition
    assert {:ok, offer} = Offerings.resolve(:stt, "morse_code", "morse")
    profile = offer.protocol.speech_protocol()
    rates = profile.sample_rates

    for invalid <- [
          16_000,
          nil,
          [],
          [16_000 | :bad],
          [16_000 | rates],
          [-100 | rates],
          [0 | rates],
          ["x" | rates],
          [8_000.0 | rates]
        ] do
      refute Recognition.protocol?(%{profile | sample_rates: invalid})
      refute Recognition.compatible?(offer.rules, %{profile | sample_rates: invalid})
    end
  end

  defp with_rates(offer, rates) do
    entry = Offering.entry(offer.id, offer.model, offer.variant, true, sample_rates: rates)
    Offering.direct(:stt, offer.provider, offer.protocol, [entry])
  end

  defp select(fields),
    do:
      CapabilitySelection.new(
        Map.merge(%{provider: "morse_code", model: "morse"}, fields),
        :speech_to_text,
        ["selection"]
      )

  defp prepare(selection, options \\ []),
    do: SpeechProviderResolution.resolve_provider(selection, "tenant", options, :speech_to_text)
end
