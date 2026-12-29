defmodule Vxpipe.CallEngine.Speech.RecognitionWindowsTest do
  use ExUnit.Case, async: true
  @moduletag :capture_log
  alias Vxpipe.CallEngine.Capability.SpeechToText
  alias Vxpipe.CallEngine.Speech.{RecognitionFixture, Session}
  alias Vxpipe.CallEngine.TestSpeechToTextTransport, as: Wire
  alias Vxpipe.CallEngine.Usage.Settlement
  alias Vxpipe.Providers.Deepgram.STTSession

  for vad <- [false, true] do
    @vad vad
    test "two unique windows survive replay with local VAD #{vad}" do
      {cap, wire, wrapper} = start(@vad)
      turn(wire, 0, 1, 0.0, 0.4, "no")

      if @vad do
        transcript(cap, "no")
      else
        assert ended(cap, "no").audio_duration_ms == 400
      end

      frame(wire, 0, 3, "EndOfTurn", 0.0, 0.4, "no")
      turn(wire, 1, 4, 0.4, 1.0, "no")

      if @vad do
        transcript(cap, "no no")
        await_window(cap, 600)
        expire(wrapper, :pre_onset)
        assert ended(cap, "no no").audio_duration_ms == 1000
      else
        assert ended(cap, "no").audio_duration_ms == 600
      end

      assert :ok = SpeechToText.finish_usage(cap)
      amounts = amounts(cap)
      assert quantities(amounts, :milliseconds) == [400, 600]
      expected = if @vad, do: 5, else: 4
      assert Enum.sum(quantities(amounts, :characters)) == expected
      assert {:ok, settled} = Settlement.derive(amounts ++ amounts)

      assert {:ok, 1_000} =
               Settlement.total(settled, :milliseconds, provenance: :provider_reported)

      assert {:ok, ^expected} =
               Settlement.total(settled, :characters, provenance: :locally_measured)

      assert {:error, :unknown_unit} = Settlement.total(settled, :tokens)
      assert {:error, :unknown_unit} = Settlement.total(settled, {:currency, "USD"})
    end
  end

  test "eager, resumed and replayed speech cannot double count a measured turn" do
    {cap, wire, _} = start(false)

    for {kind, seq} <- [
          {"StartOfTurn", 1},
          {"Update", 2},
          {"EagerEndOfTurn", 3},
          {"TurnResumed", 4},
          {"EndOfTurn", 5}
        ] do
      frame(wire, 0, seq, kind, 0.0, 0.4, "no")
    end

    assert ended(cap, "no").audio_duration_ms == 400
    turn(wire, 0, 6, 0.0, 0.4, "no")
    turn(wire, 1, 8, 0.4, 1.0, "yes")
    assert ended(cap, "yes").audio_duration_ms == 600
    refute_received {:vxpipe_stt_signal, ^cap, _, %{kind: :turn_ended}}
    assert :ok = SpeechToText.finish_usage(cap)
    observed = amounts(cap)
    assert quantities(observed, :milliseconds) == [400, 600]
    assert quantities(observed, :characters) == [2, 3]
  end

  test "a long local session can keep measuring after the native tombstone limit" do
    alias Vxpipe.CallEngine.Speech.{RecognitionWindows, STTTurnStart}
    limit = STTTurnStart.max_retired()

    index =
      Enum.reduce(0..(limit + 1), RecognitionWindows.new(), fn i, tree ->
        assert {:ok, next} = RecognitionWindows.add(tree, {2 * i, 2 * i + 1})
        next
      end)

    assert :gb_trees.size(index) <= limit
    assert :unmeasured = RecognitionWindows.add(index, {0, 1})
    assert :unmeasured = RecognitionWindows.add(index, {2 * limit, 2 * limit + 1})
    assert {:ok, _} = RecognitionWindows.add(index, {2 * limit + 1, 2 * limit + 2})
  end

  test "a queued final arriving before the previous window cannot be billed twice" do
    {cap, wire, _} = start(false)
    frame(wire, 0, 1, "StartOfTurn", 0.0, 0.0, "one")
    frame(wire, 1, 2, "StartOfTurn", 0.4, 0.4, "two")
    frame(wire, 1, 3, "EndOfTurn", 0.4, 1.0, "two")
    frame(wire, 0, 4, "EndOfTurn", 0.0, 0.4, "one")
    _ = ended(cap, "one")
    _ = ended(cap, "two")
    assert :ok = SpeechToText.finish_usage(cap)
    observed = amounts(cap)
    assert quantities(observed, :milliseconds) == [600, 400]
    assert quantities(observed, :characters) == [3, 3]
  end

  test "an empty final before failure still records its own interval without text" do
    {cap, wire, _} = start(false)
    turn(wire, 0, 1, 0.0, 0.4, "")
    assert RecognitionFixture.disconnect(cap, wire) == :deepgram
    observed = amounts(cap)
    assert quantities(observed, :milliseconds) == [400]
    assert quantities(observed, :characters) == []
  end

  test "a late final adds time after local settlement without opening another turn" do
    {cap, wire, wrapper} = start(true)
    turn(wire, 0, 1, 0.0, 0.4, "no")
    frame(wire, 1, 3, "StartOfTurn", 0.4, 0.5, "no")
    transcript(cap, "no no")
    expire(wrapper, :pre_onset)
    assert_receive {:test_stt_control, ^wire, _}, 2_000
    expire(wrapper, :final_wait)
    assert ended(cap, "no no").audio_duration_ms == 400
    frame(wire, 1, 4, "EndOfTurn", 0.4, 1.0, "no")
    frame(wire, 1, 5, "EndOfTurn", 0.4, 1.0, "no")
    assert RecognitionFixture.disconnect(cap, wire) == :deepgram
    amounts = amounts(cap)
    assert quantities(amounts, :milliseconds) == [400, 600]
    assert quantities(amounts, :characters) == [5]
    refute_received {:vxpipe_stt_signal, ^cap, _, %{kind: :turn_ended}}
  end

  test "unsettled words have no character count but a completed window survives failure" do
    {cap, wire, _} = start(true)
    turn(wire, 0, 1, 0.0, 0.4, "no")
    transcript(cap, "no")
    assert RecognitionFixture.disconnect(cap, wire) == :deepgram
    observed = amounts(cap)
    assert quantities(observed, :milliseconds) == [400]
    assert quantities(observed, :characters) == []
  end

  test "idle windows stay on their own attempt and overlap cannot inflate a later turn" do
    {cap, wire, _} = start(false)
    turn(wire, 0, 1, 0.0, 0.4, "")
    turn(wire, 1, 3, 0.4, 1.0, "word")
    assert ended(cap, "word").audio_duration_ms == 600
    turn(wire, 2, 5, 0.9, 1.5, "again")
    assert ended(cap, "again").audio_duration_ms == nil
    turn(wire, 3, 7, 1.5, 1.5, "zero")
    assert ended(cap, "zero").audio_duration_ms == 0
    assert :ok = SpeechToText.finish_usage(cap)
    observed = amounts(cap)
    assert quantities(observed, :milliseconds) == [400, 600, 0]
    assert quantities(observed, :characters) == [4, 5, 4]
  end

  defp start(vad) do
    sel = RecognitionFixture.selection("deepgram", "flux-general-en", vad: vad)

    options = [
      endpoint_hangover_ms: 5_000,
      final_wait_ms: 10_000,
      activity_options: [
        load: fn -> {:ok, :model} end,
        classify: fn _, stream, _ -> {:ok, stream, []} end
      ]
    ]

    {cap, wire, _} =
      RecognitionFixture.start(STTSession, sel, %{"api_key" => "offline-fixture"},
        ack: true,
        private: options
      )

    {cap, wire, Session.provider(:sys.get_state(cap).session)}
  end

  defp expire(wrapper, phase) do
    {_, token} = :sys.get_state(wrapper).endpoint_timer
    send(wrapper, {:local_endpoint, phase, token})
  end

  defp turn(wire, index, seq, left, right, text) do
    frame(wire, index, seq, "StartOfTurn", left, left, text)
    frame(wire, index, seq + 1, "EndOfTurn", left, right, text)
  end

  defp frame(wire, index, seq, event, left, right, text) do
    Wire.deliver(
      wire,
      JSON.encode!(%{
        type: "TurnInfo",
        event: event,
        sequence_id: seq,
        turn_index: index,
        trigger: "model",
        request_id: "fixture-ready",
        transcript: text,
        words: [],
        audio_window_start: left,
        audio_window_end: right,
        end_of_turn_confidence: 0.9
      })
    )
  end

  defp transcript(cap, text) do
    assert_receive {:vxpipe_stt_signal, ^cap, _, %{kind: :transcript_updated, text: ^text}}, 2_000
  end

  defp ended(cap, text) do
    assert_receive {:vxpipe_stt_signal, ^cap, _, %{kind: :turn_ended, text: ^text} = event}, 2_000
    event
  end

  defp await_window(cap, ms) do
    assert_receive {:vxpipe_usage_observations, ^cap,
                    [%{measurement: %{unit: :milliseconds, quantity: ^ms}}] = batch},
                   2_000

    send(self(), {:vxpipe_usage_observations, cap, batch})
  end

  defp amounts(cap) do
    receive do
      {:vxpipe_usage_observations, ^cap, records} ->
        for record <- records do
          assert record.provider.name == "deepgram"
          assert record.provider.model == "flux-general-en"
          assert record.provider.request_id == "fixture-ready"
        end

        Enum.reject(records, &is_nil(&1.measurement)) ++ amounts(cap)
    after
      0 -> []
    end
  end

  defp quantities(records, unit) do
    selected = Enum.filter(records, &(&1.measurement.unit == unit))
    assert length(Enum.uniq_by(selected, & &1.id)) == length(selected)
    assert length(Enum.uniq_by(selected, & &1.source_sequence)) == length(selected)

    for record <- selected do
      assert record.measurement.mode == :delta and record.measurement.status == :final
      record.measurement.quantity
    end
  end
end
