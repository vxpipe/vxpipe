defmodule Vxpipe.CallEngine.Speech.SegmentSpecializationTest do
  use ExUnit.Case, async: true
  @moduletag :capture_log

  alias Vxpipe.CallEngine.Speech.{
    CapabilityTree,
    Channel,
    CompleteSegmentProtocol,
    Event,
    MultiSegmentProtocol,
    RecognitionFixture,
    SegmentProtocol,
    SegmentSTT,
    Session,
    SessionTree,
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
    assert_startup_rejection(:concurrent)
  end

  test "the initializer can report rejection before the channel resumes" do
    assert_startup_rejection(:initializer_first)
  end

  test "the channel can report rejection before the initializer resumes" do
    assert_startup_rejection(:reject)
  end

  test "an event queued before startup cannot delay an explicit rejection" do
    assert_startup_rejection(:queued)
  end

  test "a provider must survive until the channel confirms startup" do
    assert_startup_rejection(:before_confirmation)
  end

  test "a provider exit after startup still reports a session failure" do
    tree = start_supervised!({CapabilityTree, owner: self()})
    assert {:ok, [_, multi]} = SegmentSTT.offerings()
    {session, _wire, _first} = connect(tree, multi, ["es", "en"])
    assert_receive {:vxpipe_speech, %{session: ^session, kind: :ready} = ready}, 2_000
    assert :ok = Session.ack(session, ready)
    Process.exit(Session.provider(session), :initialization_failed)
    assert_receive {:vxpipe_speech_closed, ^session, :session_failed}, 2_000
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

  defp assert_startup_rejection(mode) do
    tree = start_supervised!({CapabilityTree, owner: self()})
    assert {:ok, [_, multi]} = SegmentSTT.offerings()
    {session, wire, first} = connect(tree, multi, ["es", "en"], __MODULE__)
    assert first == %{"model" => "multi", "language" => "es"}

    released = watch_release(session)

    during_startup(mode, session, fn failure ->
      reject_provider(failure, session, wire)
      assert_receive {:vxpipe_speech_closed, ^session, :initialization_failed}, 2_000
    end)

    assert_receive ^released, 2_000
    refute_received {:vxpipe_speech_closed, ^session, _}
    refute_received {:vxpipe_speech, %{session: ^session}}
    refute_received {:test_stt_control, _, _}
    refute_received {:test_stt_transport_started, _, _}
  end

  # The scope must process its own tree monitor before we check for a duplicate close.
  defp watch_release(session) do
    parent = self()
    generation = session.generation
    released = make_ref()

    observe = fn
      ^released, {:noreply, %{entries: entries}}, _ when not is_map_key(entries, generation) ->
        send(parent, released)
        :done

      token, _, _ ->
        token
    end

    :ok = :sys.install(session.scope.control, {observe, released})
    released
  end

  defp during_startup(:concurrent, _session, reject), do: reject.(:reject)

  defp during_startup(:initializer_first, session, reject) do
    channel = Channel.address(session)
    :ok = :sys.suspend(channel)

    try do
      reject.(:reject)
    after
      :sys.resume(channel)
    end
  end

  defp during_startup(mode, session, reject) do
    # Let the channel see provider death before start_child returns to the initializer.
    [initializer] = Task.Supervisor.children(SessionTree.commands(session))
    true = :erlang.suspend_process(initializer)

    try do
      reject.(mode)
    after
      try do
        :erlang.resume_process(initializer)
      rescue
        ArgumentError -> :ok
      end
    end
  end

  defp reject_provider(:before_confirmation, session, _wire) do
    provider = Session.provider(session)
    send(provider, :accept)
    # The supervisor has accepted the child but Channel.started/2 has yet to run.
    assert [{_, ^provider, _, _}] =
             DynamicSupervisor.which_children(SessionTree.providers(session))

    Process.exit(provider, :initialization_failed)
  end

  defp reject_provider(mode, session, wire) do
    send(Session.provider(session), {mode, Channel.address(session)})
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

    receive do
      :accept ->
        :ok

      {:reject, _channel} ->
        {:error, :rejected}

      {:queued, channel} ->
        :ok = Event.emit(channel, :recognition_window, audio_duration_ms: 20)
        {:error, :rejected}
    after
      5_000 -> exit(:rejection_not_requested)
    end
  end
end
