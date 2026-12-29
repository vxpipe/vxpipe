defmodule Vxpipe.CallEngine.Speech.SegmentSpecializationTest do
  use ExUnit.Case, async: true
  @moduletag :capture_log

  alias Vxpipe.CallEngine.Speech.{
    CapabilityTree,
    CompleteSegmentProtocol,
    MultiSegmentProtocol,
    RecognitionFixture,
    SegmentProtocol,
    SegmentSTT,
    Session,
    STTOffering
  }

  alias Vxpipe.CallEngine.SpeechToTextRuntime
  alias Vxpipe.CallEngine.TestSpeechToTextTransport, as: Wire

  test "two live native sessions keep separate model mappings and preferences in either order" do
    tree = start_supervised!({CapabilityTree, owner: self()})
    assert {:ok, [english, multi]} = SegmentSTT.offerings()

    for {offers, saved, hint} <- [
          {[english, multi], ["es", "en"], "es"},
          {[multi, english], ["en", "es"], "en"},
          {[multi, english], [], nil}
        ] do
      sessions =
        for offer <- offers do
          {session, wire, first} = connect(tree, offer, saved)

          if offer.id == multi.id and hint != nil do
            assert first == %{"model" => "multi", "language" => hint}
          else
            assert first == %{"model" => offer.upstream}
          end

          assert_receive {:vxpipe_speech,
                          %{session: ^session, kind: :ready, readiness: :initialized} = event},
                         2_000

          assert :ok = Session.ack(session, event)
          Wire.deliver(wire, JSON.encode!(%{kind: "final", key: "A", text: offer.upstream}))
          Wire.deliver(wire, JSON.encode!(%{kind: "pause", key: "A"}))
          {session, wire, offer.upstream}
        end

      for {session, wire, expected} <- sessions do
        for kind <- [:speech_started, :transcript, :turn_ended] do
          assert_receive {:vxpipe_speech, %{session: ^session, kind: ^kind} = event}, 2_000
          if kind != :speech_started, do: assert(event.text == expected)
          assert :ok = Session.ack(session, event)
        end

        monitor = Process.monitor(wire)
        assert :ok = Session.close(session)
        assert_receive {:DOWN, ^monitor, :process, ^wire, _}, 2_000
      end
    end
  end

  test "an initialization failure closes once without trying the host default" do
    tree = start_supervised!({CapabilityTree, owner: self()})
    assert {:ok, [_, multi]} = SegmentSTT.offerings()
    {session, wire, first} = connect(tree, multi, ["es", "en"], __MODULE__)
    assert first == %{"model" => "multi", "language" => "es"}
    assert_receive {:test_stt_transport_closed, ^wire}, 2_000
    assert_receive {:vxpipe_speech_closed, ^session, :initialization_failed}, 2_000
    refute_received {:test_stt_control, _, _}
    refute_received {:test_stt_transport_started, _, _}
  end

  test "automatic-only Multi has no hint control or outgoing language" do
    assert {:ok, [_, multi]} = SegmentSTT.catalog(MultiSegmentProtocol, 0)
    saved = ["es", "en"]
    assert STTOffering.languages(multi) == nil
    assert STTOffering.hints(multi, saved) == []
    input = %{"encoding" => "linear16", "sample_rate" => 16_000}

    assert {:error, :unsupported_capability} =
             STTOffering.selection_options(multi, input, ["es"], false)

    refute_received {:test_stt_transport_started, _, _}
    assert {:ok, settings} = STTOffering.selection_options(multi, input, [], false)
    assert {:ok, descriptor} = STTOffering.configure(multi, settings)
    assert {:ok, wire} = wire()

    assert {:ok, _} =
             multi.protocol.init(
               Wire,
               wire,
               Map.put(descriptor.settings, :upstream, multi.upstream)
             )

    assert_receive {:test_stt_control, ^wire, first}
    assert JSON.decode!(first) == %{"model" => "multi"}
    assert :ok = multi.protocol.close(Wire, wire)
    assert_receive {:test_stt_transport_closed, ^wire}, 2_000
  end

  test "replacing only the final envelope keeps the original decoder strict" do
    assert {:ok, [_, original]} = SegmentSTT.offerings()
    assert {:ok, [_, special]} = SegmentSTT.catalog(CompleteSegmentProtocol, 0)
    assert special.id == original.id and special.provider == original.provider
    assert {:ok, wire} = wire()
    assert {:ok, state} = special.protocol.init(Wire, wire, %{upstream: special.upstream})
    assert_receive {:test_stt_control, ^wire, first}
    assert JSON.decode!(first) == %{"model" => "multi"}
    final = JSON.encode!(%{kind: "final", key: "A", text: "word"})
    changed = JSON.encode!(%{kind: "complete", key: "A", text: "word"})

    for {valid, invalid} <- [{original, changed}, {special, final}] do
      assert {:error, :invalid_message} = valid.protocol.decode(invalid, state)
    end

    assert {:ok, [{:segment, ?A, "word", true}], _} = original.protocol.decode(final, state)
    assert {:ok, [{:segment, ?A, "word", true}], _} = special.protocol.decode(changed, state)
    malformed = JSON.encode!(%{kind: "complete", key: "missing", text: "word"})
    assert {:error, :invalid_message} = special.protocol.decode(malformed, state)
    pause = JSON.encode!(%{kind: "pause", key: "A"})
    acknowledgment = JSON.encode!(%{kind: "ack", request: "late"})
    assert {:ok, [{:acknowledged, "late"}], _} = special.protocol.decode(acknowledgment, state)
    assert special.protocol.decode(pause, state) == SegmentProtocol.decode(pause, state)
    assert {:error, :unsupported_operation} = special.protocol.finalize(Wire, wire)
    assert :ok = special.protocol.close(Wire, wire)
    assert_receive {:test_stt_transport_closed, ^wire}, 2_000
  end

  defp wire do
    {:ok,
     start_supervised!(
       Supervisor.child_spec(
         {Wire, [owner: self(), connection: %{}, transport_options: [observer: self()]]},
         restart: :temporary
       )
     )}
  end

  defp connect(tree, offer, saved, module \\ Wire) do
    hints = STTOffering.hints(offer, saved)
    selection = RecognitionFixture.selection("fixture_segments", offer.id, languages: hints)

    assert {:ok, native, settings} =
             RecognitionFixture.resolve(SegmentSTT, selection, %{"api_key" => "synthetic"})

    assert {:ok, {SegmentSTT, public}, private} =
             SpeechToTextRuntime.provider(native, Keyword.put(settings, :wire_module, module))

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: SegmentSTT,
               options: public,
               private: private
             )

    assert_receive {:test_stt_transport_started, wire, _}, 2_000
    assert_receive {:test_stt_control, ^wire, payload}, 2_000
    {session, wire, JSON.decode!(payload)}
  end

  defdelegate start_link(options), to: Wire
  defdelegate close(wire), to: Wire
  defdelegate send_audio(wire, audio), to: Wire

  def begin_stream(wire, payload) do
    :ok = Wire.begin_stream(wire, payload)
    {:error, :rejected}
  end
end
