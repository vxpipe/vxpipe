defmodule Vxpipe.CallEngine.Speech.STTBindingTest do
  use ExUnit.Case, async: true

  @moduletag :capture_log
  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.PlanStartup.SpeechProviderResolution

  alias Vxpipe.CallEngine.Speech.{
    CapabilityTree,
    CompatibleSTT,
    RecognitionFixture,
    SegmentSTT,
    Session,
    STTBinding,
    STTOfferings
  }

  alias Vxpipe.CallEngine.{ProviderCredential, SpeechToTextRuntime, TestTenantCredentialSource}
  alias Vxpipe.CallEngine.TestSpeechToTextTransport, as: Wire
  alias Vxpipe.Providers.Deepgram.STTSession

  setup do
    tree = start_supervised!({CapabilityTree, owner: self()})
    {:ok, scope: CapabilityTree.scope(tree)}
  end

  test "a different private configuration with identical public settings cannot dial", %{
    scope: scope
  } do
    {public, private} = resolve("first", 1)

    for {tenant, version} <- [{"second", 1}, {"first", 2}] do
      {^public, other} = resolve(tenant, version)
      swapped = Keyword.put(private, :config, Keyword.fetch!(other, :config))

      assert {:ok, session, :starting} =
               Session.start(scope, provider: STTSession, options: public, private: swapped)

      assert_receive {:vxpipe_speech_closed, ^session, :initialization_failed}, 2_000
      refute_received {:test_stt_transport_started, _, _}
    end
  end

  test "a new session can reuse an authorized binding but has a new allocation", %{scope: scope} do
    {public, private} = resolve("first", 1)

    allocations =
      for _ <- 1..2 do
        assert {:ok, session, :starting} =
                 Session.start(scope, provider: STTSession, options: public, private: private)

        assert_receive {:test_stt_transport_started, _wire, _connection}, 2_000
        assert_receive {:vxpipe_speech, %{session: ^session, kind: :ready} = ready}, 2_000
        assert :ok = Session.ack(session, ready)
        assert :ok = Session.close(session)
        session.generation
      end

    assert length(Enum.uniq(allocations)) == 2
  end

  test "offline declarations are unavailable to saved Flows" do
    for host <- ["fixture_flux", "fixture_segments"] do
      assert {:error, _} = STTOfferings.installed(host)
      selection = RecognitionFixture.selection(host, "deepgram/flux")
      assert {:error, _} = CapabilitySelection.validate(selection, [])
    end
  end

  test "Workers AI remains outside the installed recognition catalog" do
    for name <- ["cloudflare", "cloudflare_workers_ai"] do
      assert {:error, _} = Vxpipe.Providers.Registry.fetch_capability(name, :stt)
    end
  end

  # Closure notification precedes slot release. Give each rejected allocation its own scope.
  for {adapter, peer} <- [{CompatibleSTT, SegmentSTT}, {SegmentSTT, CompatibleSTT}],
      {difference, source, tenant, version} <- [
        {:tenant, adapter, "second", 1},
        {:version, adapter, "first", 2},
        {:host, peer, "first", 1}
      ] do
    test "#{inspect(adapter)} rejects an English configuration from another #{difference}",
         %{scope: scope} do
      {public, private} = binding(unquote(adapter), "first", 1)
      {^public, wrong} = binding(unquote(source), unquote(tenant), unquote(version))
      swapped = Keyword.put(private, :config, Keyword.fetch!(wrong, :config))

      assert {:ok, session, :starting} =
               Session.start(scope, provider: unquote(adapter), options: public, private: swapped)

      assert_receive {:vxpipe_speech_closed, ^session, :initialization_failed}, 2_000
      refute_received {:test_stt_transport_started, _, _}
    end
  end

  defp binding(adapter, tenant, version) do
    {provider, payload} =
      case adapter do
        CompatibleSTT -> {"fixture_flux", %{"account" => "demo1", "token" => "synthetic-token"}}
        SegmentSTT -> {"fixture_segments", %{"api_key" => "synthetic"}}
      end

    selection = RecognitionFixture.selection(provider, "deepgram/flux")

    credential = %ProviderCredential{
      id: "shared-platform",
      tenant_id: tenant,
      owner: :platform,
      provider: provider,
      name: "default",
      version: version,
      auth_kind: "api_key",
      payload: payload
    }

    assert {:ok, native, settings} =
             RecognitionFixture.resolve(adapter, selection, credential, tenant: tenant)

    assert {:ok, {^adapter, public}, private} = SpeechToTextRuntime.provider(native, settings)
    {public, private}
  end

  test "an unavailable or mismatched pin cannot fall back to another credential" do
    selection = RecognitionFixture.selection("fixture_segments", "deepgram/flux")
    key = {"first", selection.provider, "default"}
    source = fn entries -> {TestTenantCredentialSource, {self(), entries}} end
    entries = %{key => %{"api_key" => "synthetic"}}

    pin = %{
      {selection.provider, "default"} => %{
        "id" => "fixture_segments-credential",
        "scope" => "tenant",
        "tenant_key" => "first"
      }
    }

    assert {:ok, _, _} =
             STTBinding.resolve(SegmentSTT, selection, "first",
               credential_source: source.(entries),
               credential_bindings: pin
             )

    stale = put_in(pin, [{selection.provider, "default"}, "id"], "other")

    for options <- [
          [credential_source: source.(%{})],
          [credential_source: source.(entries), credential_bindings: %{}],
          [credential_source: source.(entries), credential_bindings: stale],
          [
            credential_source: source.(entries),
            speech_to_text: [providers: %{SegmentSTT => [endpoint: "invalid"]}]
          ]
        ] do
      assert {:error, :invalid_configuration} =
               STTBinding.resolve(SegmentSTT, selection, "first", options)
    end

    refute_received {:test_stt_transport_started, _, _}
  end

  defp resolve(tenant, version) do
    input = %{
      provider: "deepgram",
      model: "flux-general-en",
      options: %{encoding: "linear16", sample_rate: 16_000}
    }

    assert {:ok, selection} = CapabilitySelection.new(input, :speech_to_text, [])

    credential = %ProviderCredential{
      id: "shared",
      tenant_id: tenant,
      owner: :platform,
      provider: "deepgram",
      name: "default",
      version: version,
      auth_kind: "api_key",
      payload: %{"api_key" => "same-fixture"}
    }

    bindings = %{{tenant, "deepgram", "default"} => credential}
    wire = [wire_module: Wire, wire_options: [observer: self(), ready_on_start: true]]

    options = [
      credential_source: {TestTenantCredentialSource, {self(), bindings}},
      speech_to_text: [providers: %{STTSession => wire}]
    ]

    assert {:ok, provider, settings} =
             SpeechProviderResolution.resolve_provider(
               selection,
               tenant,
               options,
               :speech_to_text
             )

    assert {:ok, {STTSession, public}, private} = SpeechToTextRuntime.provider(provider, settings)
    refute inspect(private) =~ "same-fixture"
    {public, private}
  end
end
