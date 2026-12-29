defmodule Vxpipe.CallEngine.Speech.STTEvidenceTest do
  use ExUnit.Case, async: true
  @moduletag :capture_log
  alias Vxpipe.CallEngine.Capability.SpeechToText
  alias Vxpipe.CallEngine.Speech.{Event, RecognitionFixture, SegmentSTT}
  alias Vxpipe.CallEngine.TestSpeechToTextTransport, as: Wire
  alias Vxpipe.CallEngine.Speech.{CapabilityTree, Session, SileroPoolFixture}
  alias Vxpipe.CallEngine.SpeechToTextRuntime

  test "a session acknowledgement immediately before disconnect survives without another ready signal" do
    {cap, wire, _} = start()
    acknowledge(wire, "late")
    assert RecognitionFixture.disconnect(cap, wire) == :fixture_segments
    assert_received {:vxpipe_usage_observations, ^cap, [started, failed]}
    assert started.provider.request_id == "late" and failed.provider.request_id == "late"
    assert failed.outcome == :failed
    assert started.attempt_id == failed.attempt_id
    refute_received {:vxpipe_stt_signal, ^cap, _, %{kind: :connected}}
  end

  for position <- [:before_audio, :after_audio] do
    @position position
    test "an acknowledgement #{position} preserves an immutable start on the same attempt" do
      {cap, wire, _} = start()

      if @position == :before_audio do
        acknowledge(wire, "late")
        await_id(cap, "late", System.monotonic_time(:millisecond) + 2_000)
      end

      push(cap, wire)
      assert_receive {:vxpipe_usage_observations, ^cap, [started]}, 2_000
      assert started.provider.request_id == if(@position == :before_audio, do: "late", else: nil)
      acknowledge(wire, "late")
      acknowledge(wire, "late")
      assert RecognitionFixture.disconnect(cap, wire) == :fixture_segments
      assert_received {:vxpipe_usage_observations, ^cap, [failed]}
      assert failed.provider.request_id == "late" and failed.outcome == :failed
      assert started.attempt_id == failed.attempt_id
      refute failed.request_id_conflict?
      refute_received {:vxpipe_stt_signal, ^cap, _, %{kind: :connected}}
      refute_received {:vxpipe_usage_observations, ^cap, _}
    end
  end

  test "conflicting session metadata cannot make the most recent ID eligible" do
    {cap, wire, _} = start()
    acknowledge(wire, "first")
    acknowledge(wire, "second")
    acknowledge(wire, "first")
    assert RecognitionFixture.disconnect(cap, wire) == :fixture_segments
    assert_received {:vxpipe_usage_observations, ^cap, [started, failed]}
    assert started.provider.request_id == "first"
    assert failed.request_id_conflict?
  end

  test "an acknowledgement while the detector loads stays private until adoption" do
    parent = self()

    activity =
      SileroPoolFixture.options(__MODULE__,
        load: fn ->
          send(parent, {:loading, self()})

          receive do
            :finish -> {:ok, :offline}
          end
        end,
        classify: fn _, stream, _ -> {:ok, stream, [0.0]} end
      )

    tree = start_supervised!({CapabilityTree, owner: self()})
    selection = RecognitionFixture.selection("fixture_segments", "deepgram/flux", vad: true)

    assert {:ok, native, settings} =
             RecognitionFixture.resolve(SegmentSTT, selection, %{"api_key" => "synthetic"})

    assert {:ok, public, private} = SpeechToTextRuntime.provider(native, settings)

    assert {:ok, {wrapper, options}, credentials} =
             SpeechToTextRuntime.conversation(selection, public, private)

    assert {:ok, session, :starting} =
             Session.start(CapabilityTree.scope(tree),
               provider: wrapper,
               options: options,
               private: Keyword.put(credentials, :activity_options, activity),
               consumer: nil,
               lease: self()
             )

    assert_receive {:loading, loader}, 2_000
    assert_receive {:test_stt_transport_started, wire, _}, 2_000
    provider = Session.provider(session)

    try do
      observe_ack(provider, wire, "early")
      refute_received {:vxpipe_stt_acknowledged, _, _}
    after
      send(loader, :finish)
    end

    assert_receive {:vxpipe_speech_prepared, ^session, _}, 2_000
    observe_ack(provider, wire, "conflict")
    refute_received {:vxpipe_speech, _}
    assert :ok = Session.adopt(session, self())
    assert_receive {:vxpipe_speech, %{kind: :ready} = ready}, 2_000
    assert :ok = Session.ack(session, ready)

    for expected <- ["early", "conflict"] do
      assert_receive {:vxpipe_speech,
                      %{kind: :recognition_acknowledged, provider_request_id: ^expected} = ack},
                     1_000

      assert :ok = Session.ack(session, ack)
    end

    assert :ok = Session.close(session)
  end

  defp observe_ack(provider, wire, id) do
    hook = fn
      observer,
      {:in, {:vxpipe_speech, %{kind: :recognition_acknowledged, provider_request_id: ^id}}},
      _ ->
        send(observer, {:ack_seen, id})
        :done

      observer, _, _ ->
        observer
    end

    :ok = :sys.install(provider, {hook, self()})
    acknowledge(wire, id)
    assert_receive {:ack_seen, ^id}, 2_000
    assert :ok = GenServer.call(provider, :synchronize)
  end

  test "a retired generation cannot put its ID on a replacement" do
    {cap, wire, _} = start()
    send(cap, {:caller_recovery_enabled, self(), true})
    old = :sys.get_state(cap).session
    acknowledge(wire, "old")
    Wire.disconnect(wire, :closed)
    assert_receive {:vxpipe_stt_stalled, ^cap, _, ^old, :provider_failed, offset}, 2_000
    assert {:ok, _} = SpeechToText.replace_stalled(cap, old, :provider_failed, offset)
    assert_receive {:test_stt_transport_started, new_wire, _}, 2_000
    assert_receive {:vxpipe_stt_signal, ^cap, _, %{kind: :connected}}, 2_000
    assert_received {:vxpipe_usage_observations, ^cap, [_, failed]}

    event = %Event{
      kind: :recognition_acknowledged,
      session: old,
      provider_request_id: "old",
      sequence: 2
    }

    send(cap, {:vxpipe_speech, event})
    send(cap, {:vxpipe_stt_acknowledged, old, event})
    push(cap, new_wire)
    assert_receive {:vxpipe_usage_observations, ^cap, [new_start]}, 2_000
    assert new_start.provider.request_id == nil
    assert failed.provider.request_id == "old"
    assert failed.attempt_id != new_start.attempt_id
    assert failed.attribution.service_interval_id != new_start.attribution.service_interval_id
  end

  test "invalid optional metadata cannot prevent accepted audio or hide a later real ID" do
    {cap, wire, _} = start()
    for id <- ["   ", "", nil, :binary.copy("x", 257)], do: acknowledge(wire, id)
    push(cap, wire)
    acknowledge(wire, "real")
    assert RecognitionFixture.disconnect(cap, wire) == :fixture_segments
    assert_received {:vxpipe_usage_observations, ^cap, [started]}
    assert_received {:vxpipe_usage_observations, ^cap, [failed]}
    assert started.provider.request_id == nil
    assert failed.provider.request_id == "real"
    refute failed.request_id_conflict?
  end

  test "only bounded request IDs can be reported as recognition metadata" do
    for invalid <- ["", "  ", nil, :bad, :binary.copy("x", 257)] do
      assert {:error, :invalid_event} =
               Event.build(:recognition_acknowledged, provider_request_id: invalid)
    end

    assert {:error, :invalid_event} =
             Event.build(:recognition_acknowledged, provider_request_id: "one", text: "private")

    assert {:ok, _} = Event.build(:recognition_acknowledged, provider_request_id: "one")
  end

  defp await_id(cap, id, deadline) do
    case :sys.get_state(cap).usage do
      %{provider: %{request_id: ^id}} ->
        :ok

      _ ->
        assert System.monotonic_time(:millisecond) < deadline
        await_id(cap, id, deadline)
    end
  end

  defp start do
    sel = RecognitionFixture.selection("fixture_segments", "deepgram/flux")
    RecognitionFixture.start(SegmentSTT, sel, %{"api_key" => "synthetic"})
  end

  defp acknowledge(wire, id), do: Wire.deliver(wire, JSON.encode!(%{kind: "ack", request: id}))

  defp push(cap, wire) do
    payload = :binary.copy(<<1, 0>>, 320)

    assert :ok =
             SpeechToText.push_audio(cap, %Vxpipe.CallEngine.Media.AudioFrame{
               tenant_id: "demo",
               room_id: "room",
               incarnation_id: "incarnation",
               participant_id: "caller",
               connection_id: "connection",
               track_id: "a",
               codec: :linear16,
               sample_rate: 16_000,
               channels: 1,
               sequence_number: 0,
               timestamp: 0,
               received_at: 1,
               payload: payload
             })

    assert_receive {:test_stt_audio, ^wire, ^payload}, 2_000
  end
end
