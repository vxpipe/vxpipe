defmodule Vxpipe.Providers.MorseCode.DuplexOfferingTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.{CapabilityCatalog, SpeechToSpeechRuntime, TestTenantCredentialSource}
  alias Vxpipe.CallEngine.Flow.{CapabilitySelection, DataRequest}
  alias Vxpipe.CallEngine.PlanStartup.{SpeechProviderResolution, SpeechToSpeechActivation}
  alias Vxpipe.CallEngine.Provider.MorseCode.Config
  alias Vxpipe.CallEngine.Speech.{LocalBinding, Models, Offering, Offerings, TwoWay}
  alias Vxpipe.Providers.MorseCode.{DuplexSTSSession, STSSession}

  @kind :speech_to_speech
  @id "morse-duplex"
  @activation %SpeechToSpeechActivation{system_prompt: "private-prompt", tools: []}

  @tag :duplex_parity
  test "only an explicit local selection starts the hidden session and retains its usage label" do
    assert [%{id: "morse", default: true}] = STSSession.models()

    assert [%{id: @id, default: true, name: "Morse duplex", voices: nil}] =
             DuplexSTSSession.models()

    assert DataRequest.accepts_notices?("morse_code", @id)

    for rate <- [8_000, 16_000, 24_000, 48_000] do
      signal = %{unit_duration_ms: 60, sample_rate: rate, frequency_hz: 600, amplitude: 2048}
      assert {:ok, selection} = select(@id, signal)
      assert {:ok, DuplexSTSSession} = CapabilityCatalog.adapter(selection)
      assert {:ok, {DuplexSTSSession, public} = selected, []} = prepare(selection)
      assert Map.new(public) == signal

      assert {:ok, ^selected, [activation: @activation]} =
               SpeechToSpeechRuntime.provider(selected, [], @activation)

      assert {:ok, descriptor} = DuplexSTSSession.configure(public)
      assert {:ok, config} = Config.new(Map.to_list(signal))

      assert descriptor.settings ==
               Map.merge(Map.from_struct(config), %{clock: :realtime, yield?: true})

      assert descriptor.input_format.sample_rate == rate and
               descriptor.input_format == descriptor.format

      assert descriptor.usage_identity == %{
               provider: :morse_code_duplex,
               model: :morse_code,
               provenance: :locally_measured
             }

      assert descriptor.turn_control == "provider" and
               descriptor.turn_control_supported == ["provider"]

      assert descriptor.readiness == :initialized and descriptor.endpointing == :inferred_gap
      assert descriptor.speech_start? and descriptor.response_start?
      assert descriptor.barge_in == :provider and descriptor.hold == :mute
      assert descriptor.continuity == :history_reseed and descriptor.output_on_hold == :interrupt

      assert descriptor.output_shape == :continuous and
               descriptor.output_settlement == :transcript_end

      refute descriptor.tool_cancellation?
      refute descriptor.llm_reply?
      refute_received {:tenant_credential_resolved, _, _, _}
    end
  end

  @tag :duplex_parity
  test "manual clock and scripted close remain available only to direct sessions" do
    assert {:ok, descriptor} =
             DuplexSTSSession.configure(
               model: @id,
               yield?: false,
               clock: :manual,
               scripted_closes?: true
             )

    assert %{yield?: false, clock: :manual, scripted_closes?: true} = descriptor.settings

    for options <- [
          [turn_control: "provider"],
          [model: "morse"],
          [model: @id, model: @id],
          [scripted_closes?: true],
          [scripted_closes?: nil],
          [yield?: 1],
          [clock: :invalid],
          [api_key: "fixture"],
          [voice: "morse"],
          [sample_rate: 44_100]
        ] do
      assert {:error, _} = DuplexSTSSession.configure(options)
    end

    for signal <- [
          %{clock: "manual"},
          %{yield?: true},
          %{scripted_closes?: false},
          %{turn_control: "provider"}
        ] do
      assert {:error, _} = select(@id, signal)
    end
  end

  test "exact selection sees one duplex binding without changing discovery or default" do
    assert {:ok, [ordinary]} = Offerings.installed(:sts, "morse_code")
    assert {:ok, ^ordinary} = Offerings.for_selection(:sts, "morse_code", "morse")
    assert {:error, _} = Offerings.resolve(:sts, "morse_code", @id)
    assert {:ok, private} = Offerings.for_selection(:sts, "morse_code", @id)
    assert private.session == DuplexSTSSession
    assert private.provider == :morse_code and private.id == @id
    assert private.model == Models.MorseSTS and private.variant == :duplex
    assert {:ok, selection} = select(@id)
    assert {:ok, ^private} = SpeechProviderResolution.target(selection)
    assert {:ok, descriptor} = DuplexSTSSession.configure([])
    assert descriptor.output_timing == :local_word
    assert {:ok, ^private} = LocalBinding.fetch([ordinary, private], descriptor)
    assert {:error, _} = LocalBinding.fetch([ordinary], descriptor)
    assert {:error, _} = LocalBinding.fetch([private, private], descriptor)
    refute TwoWay.compatible?(ordinary.rules, private.protocol.speech_protocol())
    refute TwoWay.compatible?(private.rules, ordinary.protocol.speech_protocol())

    for {provider, id} <- [
          {"morse_code", "morse-duplex-v2"},
          {"morse_code_api", @id},
          {"morse_code_api", "morse"}
        ] do
      assert {:error, _} = Offerings.for_selection(:sts, provider, id)
      assert {:error, _} = prepare(%{selection | model: id, provider: provider})
    end

    for changed <- [
          %{selection | credential_name: "default"},
          %{selection | vad: true},
          %{selection | provider_options: %{"voice" => "x"}},
          %{selection | languages: ["en"]}
        ] do
      assert {:error, _} = prepare(changed)
    end

    refute_received {:tenant_credential_resolved, _, _, _}
  end

  test "selection cannot shadow the public model with a second declaration" do
    assert {:ok, [ordinary]} = Offerings.installed(:sts, "morse_code")
    assert {:error, _} = Offerings.fetch([ordinary, ordinary], :sts, "morse_code", "morse")
  end

  test "a hidden profile accepts no injected runtime or credential settings" do
    assert {:ok, selection} = select(@id)
    assert {:ok, {DuplexSTSSession, _} = selected, []} = prepare(selection)

    for extra <- [
          [api_key: "fixture"],
          [wire_module: nil],
          [transport: nil],
          [speech_binding: :foreign]
        ] do
      options = [speech_to_speech: [providers: %{DuplexSTSSession => extra}]]

      assert {:error, _} =
               SpeechProviderResolution.resolve_provider(selection, "tenant", options, @kind)

      assert {:error, _} = SpeechToSpeechRuntime.provider(selected, extra, @activation)
    end
  end

  test "both sessions can be selected in either order and concurrently" do
    cases = [{"morse", STSSession, :morse_code}, {@id, DuplexSTSSession, :morse_code_duplex}]

    verify = fn {id, adapter, usage_provider} ->
      assert {:ok, selection} = select(id)
      assert {:ok, {^adapter, options}, []} = prepare(selection)
      assert {:ok, descriptor} = adapter.configure(options)
      assert descriptor.usage_identity.provider == usage_provider
      assert {:ok, offer} = Offerings.for_selection(:sts, "morse_code", id)
      assert offer.session == adapter
      assert Offering.languages(offer) == nil
      assert TwoWay.voice_catalog(offer) == :none
      refute_received {:tenant_credential_resolved, _, _, _}
      :ok
    end

    Enum.each(cases ++ Enum.reverse(cases), verify)
    assert [ok: :ok, ok: :ok] == Enum.to_list(Task.async_stream(cases, verify, timeout: 5000))
  end

  defp select(model, options \\ %{}) do
    CapabilitySelection.new(%{provider: "morse_code", model: model, options: options}, @kind, [])
  end

  defp prepare(selection) do
    options = [credential_source: {TestTenantCredentialSource, {self(), %{}}}]
    SpeechProviderResolution.resolve_provider(selection, "tenant", options, @kind)
  end
end
