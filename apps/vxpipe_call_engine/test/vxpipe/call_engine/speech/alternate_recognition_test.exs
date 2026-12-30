defmodule Vxpipe.CallEngine.Speech.AlternateRecognitionTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.{SpeechToTextRuntime, TestTenantCredentialSource}
  alias Vxpipe.CallEngine.Flow.CapabilitySelection

  alias Vxpipe.CallEngine.Speech.{
    AlternateRecognition,
    CapabilityTree,
    NativeBinding,
    Offering,
    Offerings,
    Session
  }

  alias Vxpipe.Providers.Soniox.STTSession

  test "an automatic-only host rejects hints before credentials or connection, leaving the other host unchanged" do
    {offer, selection, options} = fixture()

    assert {:error, _} =
             NativeBinding.resolve(offer, %{selection | languages: ["es"]}, "one", options)

    assert {:error, _} = NativeBinding.resolve(offer, %{selection | vad: true}, "one", options)
    assert {:error, _} = CapabilitySelection.validate(selection, [])
    refute_received {:tenant_credential_resolved, _, _, _}
    refute_received {:native_connected, _, _, _}
    assert {:ok, direct} = STTSession.configure(languages: ["es"])
    assert direct.settings.languages == ["es"]
  end

  test "one preference list remains available in either host order" do
    {restricted, _, _} = fixture()
    assert {:ok, direct} = Offerings.resolve(:stt, "soniox", "stt-rt-v6")
    prefs = ["es-MX", "en", "es"]

    for hosts <- [[restricted, direct], [direct, restricted]] do
      resolved = Map.new(hosts, &{&1.provider, Offering.hints(&1, prefs)})
      assert resolved == %{alternate: [], soniox: ["es", "en"]}
    end
  end

  test "the test host binds a different protocol, credentials and upstream name to the same variant" do
    {offer, selection, options} = fixture()
    assert {:ok, direct} = Offerings.resolve(:stt, "soniox", "stt-rt-v6")
    assert offer.model == direct.model and offer.variant == direct.variant
    refute offer.protocol == direct.protocol

    assert {:ok, provider, settings} = NativeBinding.resolve(offer, selection, "one", options)

    assert {:ok, {AlternateRecognition, public}, private} =
             SpeechToTextRuntime.provider(provider, settings)

    assert {:ok, [name: "alternate", model: "automatic"]} =
             SpeechToTextRuntime.usage_identity(AlternateRecognition, public)

    assert {:error, :invalid_configuration} =
             SpeechToTextRuntime.provider({STTSession, elem(provider, 1)}, settings)

    tree = start_supervised!({CapabilityTree, owner: self()})

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: AlternateRecognition,
               options: public,
               private: private
             )

    assert_receive {:native_connected, wire, _, "example.invalid"}, 1_000
    assert_receive {:native_sent, ^wire, {:configure, %{"recognizer" => "alt/v6"}}}
    assert_receive {:vxpipe_speech, %{kind: :ready, session: ^session} = ready}
    assert :ok = Session.ack(session, ready)
    assert :ok = Session.push_audio(session, <<0, 0>>)
    assert_receive {:native_sent, ^wire, {:audio, <<0, 0>>}}
    monitor = Process.monitor(wire)
    assert :ok = Session.close(session)
    assert_receive {:DOWN, ^monitor, :process, ^wire, _}
  end

  defp fixture do
    assert {:ok, catalog} = AlternateRecognition.offerings()
    assert {:ok, offer} = Offerings.fetch(catalog, :stt, "alternate", "automatic")

    selection = %CapabilitySelection{
      kind: :speech_to_text,
      provider: "alternate",
      model: offer.id,
      credential_name: "default",
      options: %{},
      provider_options: %{}
    }

    entries = %{{"one", "alternate", "default"} => %{"api_key" => "fixture"}}
    wire = [wire_options: [observer: self()]]

    options = [
      credential_source: {TestTenantCredentialSource, {self(), entries}},
      speech_to_text: [providers: %{AlternateRecognition => wire}]
    ]

    {offer, selection, options}
  end
end
