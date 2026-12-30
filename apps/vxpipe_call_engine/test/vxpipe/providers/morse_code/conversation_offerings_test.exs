defmodule Vxpipe.Providers.MorseCode.ConversationOfferingsTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.{
    CapabilityCatalog,
    SpeechToSpeechRuntime,
    TestTenantCredentialSource,
    VoiceCatalog
  }

  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.PlanStartup.{SpeechProviderResolution, SpeechToSpeechActivation}
  alias Vxpipe.CallEngine.Provider.MorseCode.Config
  alias Vxpipe.CallEngine.Speech.{LocalBinding, Models, Offering, Offerings, TwoWay}
  alias Vxpipe.Providers.MorseCode.{DuplexSTSSession, STSSession}

  @kind :speech_to_speech
  @controls ["provider", "external", "hybrid"]
  @rates [8_000, 16_000, 24_000, 48_000]
  @activation %SpeechToSpeechActivation{system_prompt: "private-prompt", tools: []}

  @tag :morse_lookup
  test "an unknown local ID does not select the standard session" do
    assert {:ok, selection} = select(%{})
    assert {:ok, STSSession} = CapabilityCatalog.adapter(selection)
    invalid = %{selection | model: "morse-unlisted"}
    assert {:error, _} = CapabilityCatalog.speech_options(invalid)
    assert {:error, _} = CapabilityCatalog.adapter(invalid)
  end

  @tag :morse_parity
  test "the local conversation keeps the public model, turn controls and exact signal parameters" do
    assert [
             %{
               id: "morse",
               default: true,
               name: "Morse",
               voices: nil,
               requires_llm: false,
               requires_input_stt: false,
               requires_output_stt: false
             }
           ] == STSSession.models()

    assert {:ok, default} = STSSession.configure([])
    assert default.turn_control == "provider"
    assert default.turn_control_supported == @controls
    refute default.response_start?
    assert default.input_format.sample_rate == 16_000
    assert default.format == default.input_format

    for rate <- @rates, control <- @controls do
      signal = %{unit_duration_ms: 80, sample_rate: rate, frequency_hz: 600, amplitude: 2048}
      options = Map.put(signal, :turn_control, control)
      assert {:ok, selection} = select(%{options: options})
      assert {:ok, {STSSession, public} = selected, []} = prepare(selection)
      assert Map.new(public) == options

      assert {:ok, ^selected, [activation: @activation]} =
               SpeechToSpeechRuntime.provider(selected, [], @activation)

      assert {:ok, descriptor} = STSSession.configure(public)
      assert {:ok, config} = Config.new(Map.to_list(signal))
      assert descriptor.settings == Map.put(Map.from_struct(config), :turn_control, control)
      assert descriptor.format.sample_rate == rate
      assert descriptor.input_format == descriptor.format
      assert descriptor.readiness == :initialized

      assert descriptor.endpointing ==
               if(control == "external", do: :external, else: :provider_gap)

      assert descriptor.speech_start? == (control != "external")

      assert descriptor.usage_identity == %{
               provider: :morse_code,
               model: :morse_code,
               provenance: :locally_measured
             }

      assert descriptor.turn_control == control
      assert descriptor.hold == :stop and descriptor.barge_in == :room
      assert descriptor.output_on_hold == :interrupt
      assert descriptor.output_shape == :turns and descriptor.output_settlement == :transcript_end
      refute descriptor.llm_reply?
      refute_received {:tenant_credential_resolved, _, _, _}
    end
  end

  @tag :morse_parity
  test "an explicit hidden selection still uses the duplex session" do
    assert {:ok, selection} = select(%{model: "morse-duplex"})
    assert {:ok, DuplexSTSSession} = CapabilityCatalog.adapter(selection)
    assert {:ok, {DuplexSTSSession, []} = selected, []} = prepare(selection)

    assert {:ok, ^selected, [activation: @activation]} =
             SpeechToSpeechRuntime.provider(selected, [], @activation)

    refute_received {:tenant_credential_resolved, _, _, _}
  end

  @tag :morse_parity
  test "the local conversation has no searchable or selectable voices" do
    scope = %{provider: "morse_code", capability: "speech_to_speech", model: "morse"}
    assert {:error, :invalid_voice_scope} = VoiceCatalog.describe(scope)
    assert {:error, :invalid_voice_scope} = VoiceCatalog.list(scope, %{}, %{})
    assert {:error, :invalid_voice_scope} = VoiceCatalog.get(scope, "morse", %{})
  end

  test "only the built-in profile offers credential-free local conversations" do
    assert {:ok, [offer]} = Offerings.installed(:sts, "morse_code")
    assert {:ok, ^offer} = Offerings.resolve(:sts, "morse_code", "morse")
    assert offer.model == Models.MorseSTS
    assert offer.variant == :local and offer.session == STSSession
    assert offer.rules.controls == @controls
    assert offer.rules.sample_rates == @rates
    assert offer.rules.voice_source == :none
    assert TwoWay.voice_catalog(offer) == :none
    assert Offering.languages(offer) == nil
    assert Offering.hints(offer, ["en", "es"]) == []
    assert offer.rules.timing == :untimed_control
    assert {:ok, selection} = select(%{})
    assert {:ok, ^offer} = SpeechProviderResolution.target(selection)
    assert {:ok, descriptor} = STSSession.configure([])
    assert descriptor.output_timing == :untimed_control
    assert {:ok, ^offer} = LocalBinding.fetch([offer], descriptor)
    protocol = offer.protocol.speech_protocol()
    assert TwoWay.protocol?(protocol)
    refute TwoWay.protocol?(%{protocol | auth: :api_key})
    refute TwoWay.protocol?(%{protocol | transport: :session})

    refute TwoWay.protocol?(%{
             protocol
             | profile: %{protocol.profile | readiness: :provider_acknowledged}
           })

    assert {:error, _} = Offerings.installed(:sts, "morse_code_api")
    assert {:error, _} = Offerings.resolve(:sts, "morse_code_api", "morse")
    assert {:error, _} = Offerings.resolve(:sts, "morse_code", "morse-duplex")

    for {provider, id, variant} <- [
          {:morse_code_api, "morse", :local},
          {:morse_code, "remote", :local},
          {:morse_code, "morse", :unknown}
        ] do
      entry = Offering.entry(id, offer.model, variant, true)

      assert {:error, :invalid_offering} =
               Offering.direct(:sts, provider, offer.protocol, [entry])
    end
  end

  for field <- [:input_rate, :output_rate] do
    test "local #{field} must be an integer PCM rate" do
      assert {:ok, offer} = Offerings.resolve(:sts, "morse_code", "morse")
      entry = Offering.entry(offer.id, offer.model, offer.variant, true)
      protocol = offer.protocol.speech_protocol()
      rules = Map.replace!(offer.rules, unquote(field), 16_000.0)

      assert {false, {:error, _}} =
               {TwoWay.compatible?(rules, protocol), TwoWay.narrow(rules, [], entry)}
    end
  end

  for rates <- [[], [8_000], [16_000, 16_000]] do
    test "direct comparison needs distinct rates including the default for #{inspect(rates)}" do
      assert {:ok, offer} = Offerings.resolve(:sts, "morse_code", "morse")
      rules = %{offer.rules | sample_rates: unquote(rates)}
      refute TwoWay.compatible?(rules, offer.protocol.speech_protocol())
    end
  end

  for {defect, value} <- [
        nil_rates: nil,
        duplicate_rates: [8_000 | @rates],
        wrong_profile: :hosted
      ] do
    test "direct local protocol comparison rejects #{defect}" do
      assert {:ok, offer} = Offerings.resolve(:sts, "morse_code", "morse")
      protocol = offer.protocol.speech_protocol()

      changed =
        case unquote(value) do
          :hosted ->
            %{protocol | profile: %{protocol.profile | readiness: :provider_acknowledged}}

          rates ->
            %{protocol | sample_rates: rates}
        end

      refute TwoWay.protocol?(changed)
      refute TwoWay.compatible?(offer.rules, changed)
    end
  end

  test "a declaration can restrict signals and control without expanding either" do
    assert {:ok, offer} = Offerings.resolve(:sts, "morse_code", "morse")
    entry = Offering.entry(offer.id, offer.model, offer.variant, true)
    limited = %{entry | settings: [controls: ["provider"], sample_rates: [16_000]]}
    assert {:ok, [restricted]} = Offering.direct(:sts, offer.provider, offer.protocol, [limited])
    assert {:ok, configured} = TwoWay.configure(restricted, [])
    assert configured.turn_control_supported == ["provider"]
    assert configured.format.sample_rate == 16_000
    assert {:error, _} = TwoWay.configure(restricted, turn_control: "hybrid")
    assert {:error, _} = TwoWay.configure(restricted, sample_rate: 24_000)
    assert {:ok, _} = TwoWay.configure(offer, turn_control: "hybrid", sample_rate: 24_000)

    for limits <- [
          [controls: ["external"]],
          [controls: ["provider", "unknown"]],
          [sample_rates: [8_000]],
          [sample_rates: [16_000, 32_000]],
          [sample_rates: [16_000, 16_000]],
          [voice_default: "morse"],
          [languages: ["en"]]
        ] do
      assert {:error, :invalid_offering} =
               Offering.direct(:sts, offer.provider, offer.protocol, [%{entry | settings: limits}])
    end
  end

  for {field, value} <- [
        credential_name: "default",
        languages: ["en"],
        vad: true,
        provider_options: %{"voice" => "other"}
      ] do
    @tag :morse_lookup
    test "an unchecked #{field} cannot widen the local conversation" do
      assert {:ok, selection} = select(%{})

      assert {:error, _} =
               prepare(Map.put(selection, unquote(field), unquote(Macro.escape(value))))

      refute_received {:tenant_credential_resolved, _, _, _}
    end
  end

  for key <- [:api_key, :wire_module, :transport, :speech_binding, :credential_identity] do
    @tag :morse_lookup
    test "the local conversation rejects runtime #{key} at both boundaries" do
      assert {:ok, selection} = select(%{})
      opts = [{unquote(key), if(unquote(key) == :transport, do: nil, else: "fixture")}]
      assert {:error, _} = prepare(selection, opts)
      direct = SpeechToSpeechRuntime.provider({STSSession, []}, opts)
      activated = SpeechToSpeechRuntime.provider({STSSession, []}, opts, @activation)
      assert {{:error, _}, {:error, _}} = {direct, activated}
      refute_received {:tenant_credential_resolved, _, _, _}
    end
  end

  @tag :morse_parity
  test "the public turn-based session rejects foreign settings and invalid codes" do
    assert {:error, _} = select(%{credential_name: "default"})

    for options <- [
          [turn_control: "automatic"],
          [clock: :manual],
          [voice: "morse"],
          [sample_rate: 12_345],
          [output_timing: :receipt],
          [model: "morse-duplex"],
          [model: "morse", model: "morse"]
        ] do
      assert {:error, _} = STSSession.configure(options)
    end

    refute_received {:tenant_credential_resolved, _, _, _}
  end

  defp select(extra) do
    CapabilitySelection.new(
      Map.merge(%{provider: "morse_code", model: "morse"}, extra),
      @kind,
      []
    )
  end

  defp prepare(selection, settings \\ []) do
    options = [
      credential_source: {TestTenantCredentialSource, {self(), %{}}},
      speech_to_speech: [providers: %{STSSession => settings}]
    ]

    SpeechProviderResolution.resolve_provider(selection, "tenant", options, @kind)
  end
end
