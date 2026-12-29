defmodule Vxpipe.CallEngine.Speech.SegmentSTTTest do
  use ExUnit.Case, async: true
  @moduletag :capture_log
  alias Vxpipe.CallEngine.Capability.SpeechToText

  alias Vxpipe.CallEngine.Speech.{
    CompatibleSTT,
    RecognitionFixture,
    SegmentSTT,
    Session,
    STTOffering,
    STTOfferings
  }

  alias Vxpipe.CallEngine.SpeechToTextRuntime
  alias Vxpipe.CallEngine.TestSpeechToTextTransport, as: Wire
  @english "deepgram/flux"
  @multi "deepgram/flux-multi"
  @key %{"api_key" => "synthetic"}

  test "initialization only enables audio and does not establish a billable attempt" do
    {cap, wire, _} = start()
    assert RecognitionFixture.disconnect(cap, wire) == :fixture_segments
    refute_received {:vxpipe_usage_observations, ^cap, _}
  end

  test "blank finals seal the latest nonempty words for each key" do
    {cap, wire, _} = start()
    frame(wire, "A", "partial", "one")
    frame(wire, "A", "final", "")
    frame(wire, "B", "partial", "two")
    frame(wire, "B", "final", " ")
    pause(wire, "B")
    assert signal(cap, :turn_ended).text == "one two"
  end

  test "a second segment cannot displace an unfinished provider-owned segment" do
    {cap, wire, _} = start()
    monitor = Process.monitor(cap)
    frame(wire, "A", "partial", "unfinished")
    assert signal(cap, :transcript_updated).text == "unfinished"
    frame(wire, "B", "final", "two")
    assert_receive {:DOWN, ^monitor, :process, ^cap, :provider_failed}, 2_000
    refute_received {:vxpipe_stt_signal, ^cap, _, %{kind: :turn_ended}}
  end

  test "a partial can change, repeated segment A is ignored and distinct segment B can repeat the same words" do
    {cap, wire, _} = start()
    assert_receive {:test_stt_control, ^wire, first}
    assert JSON.decode!(first) == %{"model" => "english"}
    frame(wire, "A", "partial", "n")
    signal(cap, :turn_started)
    assert signal(cap, :transcript_updated).text == "n"
    frame(wire, "A", "final", "no")
    assert signal(cap, :transcript_updated).text == "no"
    frame(wire, "A", "final", "no")
    frame(wire, "B", "final", "no")
    assert signal(cap, :transcript_updated).text == "no no"
    refute_received {:vxpipe_stt_signal, ^cap, _, %{kind: :turn_ended}}
    pause(wire, "B")
    ended = signal(cap, :turn_ended)
    assert ended.text == "no no"
    assert ended.audio_duration_ms == nil
    assert ended.request_id == nil
    pause(wire, "B")
    frame(wire, "A", "final", "stale")
    frame(wire, "C", "final", "yes")
    pause(wire, "C")
    assert signal(cap, :turn_started).turn_ref != ended.turn_ref
    assert signal(cap, :transcript_updated).text == "yes"
    assert signal(cap, :turn_ended).text == "yes"
    refute_received {:vxpipe_stt_signal, ^cap, _, _}
    assert :ok = SpeechToText.finish_usage(cap)
    assert_received {:vxpipe_usage_observations, ^cap, [started]}
    assert_received {:vxpipe_usage_observations, ^cap, [first_turn]}
    assert_received {:vxpipe_usage_observations, ^cap, [second_turn]}
    assert_received {:vxpipe_usage_observations, ^cap, [finished]}
    assert finished.outcome == :succeeded
    assert first_turn.measurement.quantity == 5
    assert second_turn.measurement.quantity == 3

    for item <- [started, first_turn, second_turn, finished] do
      assert item.provider.name == "fixture_segments"
      assert item.provider.model == @english
      assert item.provider.request_id == nil
      assert item.attempt_id == started.attempt_id
    end

    refute_received {:vxpipe_usage_observations, ^cap, _}
    refute_received {:test_stt_control, ^wire, _}
  end

  test "Multi specializes the first message only and denied transcript storage permits no quantity" do
    {cap, wire, _} = start(@multi, [languages: ["es"]], save: false)
    assert_receive {:test_stt_control, ^wire, first}
    assert JSON.decode!(first) == %{"model" => "multi", "language" => "es"}
    frame(wire, "A", "final", "hola")
    pause(wire, "A")
    assert signal(cap, :turn_ended).text == "hola"
    assert :ok = SpeechToText.finish_usage(cap)
    assert_received {:vxpipe_usage_observations, ^cap, [started]}
    assert_received {:vxpipe_usage_observations, ^cap, [operation]}
    assert_received {:vxpipe_usage_observations, ^cap, [finished]}
    assert operation.outcome == :succeeded and operation.measurement == nil
    assert operation.source_sequence != nil and finished.source_sequence == nil
    assert finished.provider.model == @multi
    assert started.measurement == nil and finished.measurement == nil
    assert finished.outcome == :succeeded
    refute_received {:vxpipe_usage_observations, ^cap, _}
  end

  test "the local cutoff settles once with or without a final and the next segment starts fresh" do
    opts = [
      endpoint_hangover_ms: 5_000,
      final_wait_ms: 10_000,
      activity_options: [
        load: fn -> {:ok, :model} end,
        classify: fn _, stream, _ -> {:ok, stream, []} end
      ]
    ]

    {cap, wire, _} = start(@english, [vad: true], private: opts)
    assert_receive {:test_stt_control, ^wire, _}
    wrapper = Session.provider(:sys.get_state(cap).session)

    for {key, finish, text} <- [{"A", :timeout, "hi"}, {"B", :final, "bye"}] do
      frame(wire, key, "partial", text)
      assert signal(cap, :transcript_updated).text == text
      expire(wrapper, :pre_onset)
      assert :sys.get_state(wrapper).local.phase == :finalizing
      if finish == :timeout, do: expire(wrapper, :final_wait)

      if finish == :final do
        frame(wire, "A", "final", "stale")
        frame(wire, key, "final", text <> "!")
      end

      assert signal(cap, :turn_ended).text == if(finish == :timeout, do: text, else: text <> "!")
      pause(wire, key)
    end

    assert RecognitionFixture.disconnect(cap, wire) == :fixture_segments
    refute_received {:test_stt_control, ^wire, _}
    refute_received {:vxpipe_stt_signal, ^cap, _, %{kind: :turn_ended}}
  end

  test "malformed frames retire the allocation and the replacement starts without prior content" do
    {cap, wire, _} = start()
    send(cap, {:caller_recovery_enabled, self(), true})
    old = :sys.get_state(cap).session
    audio = :binary.copy(<<1, 0>>, 320)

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
               payload: audio
             })

    assert_receive {:test_stt_audio, ^wire, ^audio}, 2_000
    frame(wire, "A", "partial", "unfinished")
    assert signal(cap, :transcript_updated).text == "unfinished"
    Wire.deliver(wire, "{}")
    assert_receive {:vxpipe_stt_stalled, ^cap, _, ^old, :provider_failed, offset}, 2_000
    assert {:ok, replacement} = SpeechToText.replace_stalled(cap, old, :provider_failed, offset)
    assert replacement.generation != old.generation
    assert_receive {:test_stt_transport_started, new_wire, _}, 2_000
    signal(cap, :connected)
    frame(new_wire, "A", "final", "new")
    pause(new_wire, "A")
    assert signal(cap, :turn_ended).text == "new"
    assert :ok = SpeechToText.finish_usage(cap)
    assert_received {:vxpipe_usage_observations, ^cap, [%{outcome: :failed} = failed]}

    assert_received {:vxpipe_usage_observations, ^cap,
                     [%{outcome: :succeeded, measurement: nil} = terminal]}

    assert failed.attempt_id != terminal.attempt_id
    refute_received {:test_stt_audio, ^new_wire, _}
  end

  test "an oversized transcript is refused and the connection is closed" do
    {cap, wire, _} = start()
    monitor = Process.monitor(cap)
    frame(wire, "A", "partial", :binary.copy("x", 65_537))
    assert_receive {:DOWN, ^monitor, :process, ^cap, :provider_failed}, 2_000
    assert_receive {:test_stt_transport_closed, ^wire}, 2_000
    refute_received {:vxpipe_stt_signal, ^cap, _, %{kind: :turn_ended}}
  end

  test "the offer owns hint admission and protocol selection" do
    refute match?({:ok, _}, STTOfferings.installed("fixture_segments"))
    assert {:ok, [english, multi]} = SegmentSTT.offerings()
    assert [%{id: @english, default: true}, %{id: @multi, default: false}] = SegmentSTT.models()
    assert STTOffering.languages(english) == nil
    assert %{max_hints: 1} = STTOffering.languages(multi)

    for order <- [[english, multi], [multi, english]], offer <- order do
      saved = ["es", "en"]
      assert STTOffering.hints(offer, saved) == if(offer.default, do: [], else: ["es"])

      assert STTOffering.hints(offer, Enum.reverse(saved)) ==
               if(offer.default, do: [], else: ["en"])

      assert STTOffering.hints(offer, []) == []

      assert {:ok, descriptor} =
               STTOffering.configure(offer, encoding: :linear16, sample_rate: 16_000)

      assert descriptor.readiness == :initialized
      assert descriptor.endpointing == :provider_gap

      refute descriptor.turn_finalize? or descriptor.resume? or descriptor.eager_end? or
               descriptor.finite_input?
    end

    for sel <- [
          selection(@multi, languages: ["xx"]),
          selection(@multi, languages: ["es", "en"]),
          selection(@english, languages: ["en"]),
          selection("missing"),
          %{selection(@english) | provider_options: %{"protocol" => "changed"}},
          %{selection(@english) | options: %{"endpoint" => "injected"}}
        ] do
      assert {:error, _} = RecognitionFixture.resolve(SegmentSTT, sel, @key)
    end

    refute_received {:test_stt_transport_started, _, _}
  end

  test "matching model and name cannot authorize a different host or tenant" do
    assert {:ok, {SegmentSTT, original}, settings} =
             RecognitionFixture.resolve(SegmentSTT, selection(@english), @key)

    assert {:ok, {SegmentSTT, foreign}, _} =
             RecognitionFixture.resolve(SegmentSTT, selection(@english), @key, tenant: "other")

    compatible = RecognitionFixture.selection("fixture_flux", @english)

    assert {:ok, {CompatibleSTT, other}, _} =
             RecognitionFixture.resolve(CompatibleSTT, compatible, %{
               "account" => "tenant",
               "token" => "synthetic"
             })

    assert {:ok, _, _} = SpeechToTextRuntime.provider({SegmentSTT, original}, settings)

    for config <- [foreign, other] do
      assert {:error, _} = SpeechToTextRuntime.provider({SegmentSTT, config}, settings)
    end

    refute_received {:test_stt_transport_started, _, _}
  end

  defp selection(model, opts \\ []),
    do: RecognitionFixture.selection("fixture_segments", model, opts)

  defp start(model \\ @english, fields \\ [], opts \\ []),
    do: RecognitionFixture.start(SegmentSTT, selection(model, fields), @key, opts)

  defp signal(cap, kind) do
    assert_receive {:vxpipe_stt_signal, ^cap, _, %{kind: ^kind} = signal}, 2_000
    signal
  end

  defp expire(wrapper, phase) do
    {_, token} = :sys.get_state(wrapper).endpoint_timer
    send(wrapper, {:local_endpoint, phase, token})
  end

  defp frame(wire, key, kind, text),
    do: Wire.deliver(wire, JSON.encode!(%{key: key, kind: kind, text: text}))

  defp pause(wire, key), do: Wire.deliver(wire, JSON.encode!(%{key: key, kind: "pause"}))
end
