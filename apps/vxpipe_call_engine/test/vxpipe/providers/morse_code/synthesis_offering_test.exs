defmodule Vxpipe.Providers.MorseCode.SynthesisOfferingTest do
  use ExUnit.Case, async: true
  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.PlanStartup.SpeechProviderResolution
  alias Vxpipe.CallEngine.Provider.MorseCode.Config
  alias Vxpipe.CallEngine.Provider.MorseCodeTTS.Session, as: Encoder
  alias Vxpipe.CallEngine.Speech.{Models, Offering, Offerings, Synthesis}

  alias Vxpipe.CallEngine.{
    SpeechRuntimeOptions,
    SpeechToTextRuntime,
    TestTenantCredentialSource,
    TextToSpeechRuntime
  }

  alias Vxpipe.Providers.MorseCode.{STTSession, TTSSession}

  test "local and hosted synthesis variants cannot exchange their protocol or provider" do
    assert {:ok, local} = Offerings.resolve(:tts, "morse_code", "morse")
    assert {:ok, hosted} = Offerings.resolve(:tts, "morse_code_api", "morse_v1")
    assert local.model == Models.MorseTTS and hosted.model == Models.MorseTTS
    assert local.variant == :local and hosted.variant == :v1
    assert local.session == TTSSession
    assert local.rules.timing == :untimed_control
    assert [%{id: "morse", voices: nil, default: true}] = TTSSession.models()
    assert Offering.languages(local) == nil
    assert Offering.hints(local, ["en"]) == []
    profile = local.protocol.speech_protocol()
    assert profile.transport == :local
    refute Synthesis.protocol?(%{profile | auth: :api_key})
    refute Synthesis.protocol?(%{profile | timing: :word})
    refute Synthesis.protocol?(%{profile | interruption: :drain_context})

    for {provider, protocol, variant} <- [
          {:morse_code_api, local.protocol, :local},
          {:morse_code, hosted.protocol, :local},
          {:morse_code, local.protocol, :v1}
        ] do
      entry = Offering.entry(local.id, local.model, variant, true)
      assert {:error, :invalid_offering} = Offering.direct(:tts, provider, protocol, [entry])
    end
  end

  test "no credential is requested and all local timing controls survive preparation" do
    for rate <- [8_000, 16_000, 24_000, 48_000] do
      timing = %{unit_duration_ms: 80, sample_rate: rate, frequency_hz: 600, amplitude: 2048}
      assert {:ok, selection} = select(%{options: timing})
      assert {:ok, {TTSSession, public} = selected, settings} = prepare(selection)
      assert Map.new(public) == timing
      refute_received {:tenant_credential_resolved, _, _, _}
      assert {:ok, ^selected, [], descriptor} = TextToSpeechRuntime.provider(selected, settings)
      assert {:ok, config} = Config.new(Map.to_list(timing))
      assert descriptor.settings == config
      assert descriptor.format.sample_rate == rate

      assert descriptor.cache_identity ==
               :crypto.hash(:sha256, :erlang.term_to_binary({:morse_tts, 1, config}))

      assert descriptor.usage_identity == %{
               provider: :morse_code,
               model: :morse_code,
               provenance: :locally_measured
             }

      assert descriptor.readiness == :initialized
    end
  end

  test "adapter and direct encoder accept only local synthesis limits" do
    for module <- [TTSSession, Encoder] do
      runtime = [providers: %{module => [maximum_requests: 3]}]

      assert {:ok, [maximum_requests: 3]} =
               SpeechRuntimeOptions.resolve(runtime, module, :text_to_speech)

      assert {:ok, {^module, []}, [], _} =
               TextToSpeechRuntime.provider({module, []}, maximum_requests: 3)

      assert {:error, _} = SpeechToTextRuntime.provider({module, []}, [])

      for field <- [
            :wire_module,
            :wire_options,
            :transport,
            :credential_identity,
            :speech_binding,
            :request_module,
            :config
          ] do
        assert {:error, _} = TextToSpeechRuntime.provider({module, []}, [{field, __MODULE__}])
      end

      assert {:error, _} = TextToSpeechRuntime.provider({module, []}, maximum_requests: 0)

      assert {:error, _} =
               SpeechRuntimeOptions.resolve(
                 [providers: %{module => [maximum_requests: 0]}],
                 module,
                 :text_to_speech
               )
    end

    assert {:error, _} = TextToSpeechRuntime.provider({STTSession, []}, [])

    assert {:error, _} =
             TextToSpeechRuntime.provider({Vxpipe.Providers.MorseCode.Remote.TTSSession, []}, [])
  end

  test "local preparation refuses private overrides, a voice and invalid tone options" do
    assert {:ok, selection} = select(%{})
    assert {:error, _} = prepare(%{selection | credential_name: "saved"})
    assert {:error, _} = prepare(%{selection | model: "morse_v1"})
    assert {:error, _} = prepare(selection, wire_module: __MODULE__)

    for input <- [
          %{languages: ["en"]},
          %{options: %{voice: "morse"}},
          %{options: %{api_key: "fixture"}},
          %{options: %{sample_rate: 44_100}},
          %{options: %{unit_duration_ms: 1}}
        ] do
      assert {:error, _} = select(input)
    end

    refute_received {:tenant_credential_resolved, _, _, _}
  end

  test "an offering can narrow local rates but cannot introduce a voice" do
    assert {:ok, local} = Offerings.resolve(:tts, "morse_code", "morse")
    entry = Offering.entry("morse", local.model, :local, true, sample_rates: [16_000])
    assert {:ok, [limited]} = Offering.direct(:tts, :morse_code, local.protocol, [entry])
    assert {:ok, selection} = select(%{options: %{sample_rate: 48_000}})
    assert {:error, _} = Offering.selection_options(limited, selection)
    assert {:ok, _} = Offering.selection_options(local, selection)
    assert {:ok, []} = Offering.selection_options(limited, %{selection | options: %{}})

    assert {:error, _} =
             Offering.direct(:tts, :morse_code, local.protocol, [
               %{entry | settings: [voice_default: "morse"]}
             ])
  end

  test "a host cannot advertise input-text language detection on a tone model" do
    for {provider, id} <- [{"morse_code", "morse"}, {"morse_code_api", "morse_v1"}] do
      assert {:ok, direct} = Offerings.resolve(:tts, provider, id)
      assert Offering.languages(direct) == nil

      for settings <- [[language_default: "input_text"], [input_text_fallback?: true]] do
        entry = Offering.entry(id, direct.model, direct.variant, true, settings)

        assert {:error, :invalid_offering} =
                 Offering.direct(:tts, direct.provider, direct.protocol, [entry])
      end
    end
  end

  test "an offering-specific rate becomes the default without changing the saved local choice" do
    assert {:ok, direct} = Offerings.resolve(:tts, "morse_code", "morse")
    assert {:ok, selected} = select(%{})
    assert {:ok, []} = Offering.selection_options(direct, selected)

    entry =
      Offering.entry(direct.id, direct.model, :local, true,
        sample_rate: 8_000,
        sample_rates: [8_000, 24_000]
      )

    assert {:ok, [restricted]} = Offering.direct(:tts, direct.provider, direct.protocol, [entry])
    assert {:ok, [sample_rate: 8_000]} = Offering.selection_options(restricted, selected)

    assert {:ok, [sample_rate: 24_000]} =
             Offering.selection_options(restricted, %{
               selected
               | options: %{"sample_rate" => 24_000}
             })

    assert {:ok, []} = Offering.selection_options(direct, selected)
  end

  defp select(extra),
    do:
      CapabilitySelection.new(
        Map.merge(%{provider: "morse_code", model: "morse"}, extra),
        :text_to_speech,
        []
      )

  defp prepare(selection, settings \\ []) do
    opts = [
      credential_source: {TestTenantCredentialSource, {self(), %{}}},
      text_to_speech: [providers: %{TTSSession => settings}]
    ]

    SpeechProviderResolution.resolve_provider(selection, "tenant", opts, :text_to_speech)
  end
end
