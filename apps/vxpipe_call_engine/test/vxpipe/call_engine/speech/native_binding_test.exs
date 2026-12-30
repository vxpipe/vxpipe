defmodule Vxpipe.CallEngine.Speech.NativeBindingTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Flow.CapabilitySelection
  alias Vxpipe.CallEngine.PlanStartup.SpeechProviderResolution
  alias Vxpipe.CallEngine.Speech.{CapabilityTree, NativeWire, Session}
  alias Vxpipe.CallEngine.{ProviderCredential, SpeechToTextRuntime, TestTenantCredentialSource}
  alias Vxpipe.Providers.Soniox.STTSession

  @moduletag :capture_log

  setup do
    tree = start_supervised!({CapabilityTree, owner: self()})
    {:ok, scope: CapabilityTree.scope(tree)}
  end

  test "regional selection admits two turns over one prepared session", %{scope: scope} do
    {public, private} = resolve("one", 1)

    assert {:ok, session, :starting} =
             Session.start(scope, provider: STTSession, options: public, private: private)

    assert_receive {:native_connected, peer, owner, "stt-rt.jp.soniox.com"}, 1_000
    assert_receive {:native_sent, ^peer, {:configure, json}}
    assert %{"model" => "stt-rt-v6", "language_hints" => ["es", "en"]} = JSON.decode!(json)
    acknowledge(session, :ready)

    turns =
      for text <- ["first", "second"] do
        assert :ok = Session.push_audio(session, <<1, 0>>)
        assert_receive {:native_sent, ^peer, {:audio, <<1, 0>>}}
        tokens = [%{text: text, is_final: true}, %{text: "<end>", is_final: true}]
        send(owner, {:vxpipe_stt_transport, peer, {:message, JSON.encode!(%{tokens: tokens})}})
        acknowledge(session, :speech_started)
        ended = acknowledge(session, :turn_ended)
        assert ended.text == text
        ended.turn_ref
      end

    assert length(Enum.uniq(turns)) == 2
    monitor = Process.monitor(peer)
    assert :ok = Session.close(session)
    assert_receive {:DOWN, ^monitor, :process, ^peer, _}
  end

  for {case_name, tenant, version} <- [
        {:tenant, "two", 1},
        {:version, "one", 2},
        {:attempt, "one", 1}
      ] do
    test "a configuration from another #{case_name} cannot start even with identical public settings and key",
         %{scope: scope} do
      {public, private} = resolve("one", 1)
      {^public, other} = resolve(unquote(tenant), unquote(version))
      swapped = Keyword.put(private, :config, Keyword.fetch!(other, :config))
      rejected(scope, public, swapped)
    end
  end

  test "dropping the proof cannot turn a resolved configuration into a standalone one", %{
    scope: scope
  } do
    {public, private} = resolve("one", 1)
    rejected(scope, public, Keyword.delete(private, :speech_binding))
  end

  test "credential cache metadata must identify the same authenticated attempt" do
    {selection, options} = inputs("one", 1)
    assert {:ok, selected, settings} = prepare(selection, "one", options)
    identity = Keyword.fetch!(settings, :credential_identity)

    for wrong <- [
          Map.put(identity, "version", 1.0),
          Map.put(identity, "version", 2),
          Map.put(identity, "id", "other"),
          nil
        ] do
      assert {:error, :invalid_configuration} =
               SpeechToTextRuntime.provider(
                 selected,
                 Keyword.put(settings, :credential_identity, wrong)
               )
    end
  end

  test "invalid transport choices and injected public options are rejected before credential lookup" do
    {selection, options} = inputs("one", 1)

    for wire <- [[wire_module: nil], [wire_module: String], [wire_options: :bogus]] do
      invalid = Keyword.put(options, :speech_to_text, providers: %{STTSession => wire})
      assert {:error, _} = prepare(selection, "one", invalid)
    end

    assert {:error, _} =
             prepare(%{selection | options: %{"endpoint" => "invalid"}}, "one", options)

    refute_received {:tenant_credential_resolved, _, _, _}
  end

  test "a socket with no setup command is rejected before resolving credentials" do
    {selection, options} = inputs("one", 1)
    wire = [wire_module: Vxpipe.Providers.Cartesia.STTSocket]
    invalid = Keyword.put(options, :speech_to_text, providers: %{STTSession => wire})
    assert {:error, _} = prepare(selection, "one", invalid)
    refute_received {:tenant_credential_resolved, _, _, _}
  end

  test "the authenticated handoff cannot switch wires or transport settings", %{scope: scope} do
    {public, private} = resolve("one", 1)
    replaced = Keyword.put(private, :wire_options, observer: self(), extra: true)
    rejected(scope, public, replaced)
  end

  test "an incomplete wire cannot start after preparation", %{scope: scope} do
    {public, private} = resolve("one", 1)
    swapped = Keyword.put(private, :wire_module, Vxpipe.CallEngine.TestSpeechToTextTransport)
    rejected(scope, public, swapped)
    refute_received {:test_stt_transport_started, _, _}
  end

  test "wrong pins and mismatched capability cannot start or silently choose another binding" do
    {selection, options} = inputs("one", 1)

    for pin <- [%{}, %{{"soniox", "default"} => %{"id" => "other"}}] do
      assert {:error, _} =
               prepare(selection, "one", Keyword.put(options, :credential_bindings, pin))
    end

    assert {:error, _} =
             SpeechProviderResolution.resolve_provider(selection, "one", options, :text_to_speech)

    refute_received {:native_connected, _, _, _}
  end

  defp rejected(scope, public, private) do
    assert {:ok, session, :starting} =
             Session.start(scope, provider: STTSession, options: public, private: private)

    assert_receive {:vxpipe_speech_closed, ^session, :initialization_failed}, 1_000
    refute_received {:native_connected, _, _, _}
  end

  defp acknowledge(session, kind) do
    assert_receive {:vxpipe_speech, %{session: ^session, kind: ^kind} = event}, 1_000
    assert :ok = Session.ack(session, event)
    event
  end

  defp resolve(tenant, version) do
    {selection, options} = inputs(tenant, version)
    assert {:ok, selected, settings} = prepare(selection, tenant, options)
    assert {:ok, {STTSession, public}, private} = SpeechToTextRuntime.provider(selected, settings)
    refute inspect(private) =~ "shared-fixture"
    {public, private}
  end

  defp prepare(selection, tenant, options),
    do: SpeechProviderResolution.resolve_provider(selection, tenant, options, :speech_to_text)

  defp inputs(tenant, version) do
    input = %{provider: "soniox", model: "stt-rt-v6", languages: ["es", "en"]}
    assert {:ok, selection} = CapabilitySelection.new(input, :speech_to_text, [])

    credential = %ProviderCredential{
      id: "shared",
      tenant_id: tenant,
      owner: :platform,
      provider: "soniox",
      name: "default",
      version: version,
      auth_kind: "api_key",
      payload: %{"api_key" => "shared-fixture", "region" => "jp"}
    }

    bindings = %{{tenant, "soniox", "default"} => credential}
    wire = [wire_module: NativeWire, wire_options: [observer: self()]]

    {selection,
     [
       credential_source: {TestTenantCredentialSource, {self(), bindings}},
       speech_to_text: [providers: %{STTSession => wire}]
     ]}
  end
end
