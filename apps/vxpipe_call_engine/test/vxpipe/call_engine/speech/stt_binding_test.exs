defmodule Vxpipe.CallEngine.Speech.STTBindingTest do
  use ExUnit.Case, async: true

  @moduletag :capture_log
  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.PlanStartup.SpeechProviderResolution
  alias Vxpipe.CallEngine.Speech.{CapabilityTree, Session}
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
