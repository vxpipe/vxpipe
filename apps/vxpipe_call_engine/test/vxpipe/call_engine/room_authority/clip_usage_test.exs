defmodule Vxpipe.CallEngine.RoomAuthority.ClipUsageTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Archive.Recorder
  alias Vxpipe.CallEngine.RoomAuthority.{State, UsageObservations, UsageSource}
  alias Vxpipe.CallEngine.RoomAuthority.SpeechToSpeech.ClipUsage
  alias Vxpipe.CallEngine.Speech.{ClipGrant, ClipPermit}
  alias Vxpipe.CallEngine.Usage.{ProviderContext, SpeechToTextSession}

  @expiry ~U[2027-02-01 01:23:45Z]

  setup do
    {:ok, provider} =
      ProviderContext.new(name: "google", integration_id: "agent-stt", model: "test-buffered")

    runtime = %{
      participant_id: "agent",
      activation_id: "original",
      call_id: "call",
      agent_transcription: %{usage_provider: provider}
    }

    recorder = %Recorder{port: nil, participant_activations: %{}, dialer_usage: {self(), @expiry}}

    state =
      struct(State,
        snapshot: %{tenant_id: "tenant", room_id: "room", incarnation_id: "incarnation"},
        archive_recorder: recorder,
        speech_to_speech_runtime: runtime
      )

    permit = ClipPermit.new(ClipGrant.new(%{}, 20), self())

    entry = %{
      permit: permit,
      usage: ClipUsage.new(state),
      segments: [],
      outcome: nil,
      status: {:error, :revoked}
    }

    # The speech participant has already retired. The room still owns its pending measurement.
    %{
      state: %{state | agent_clips: [entry], speech_to_speech_runtime: nil},
      entry: entry,
      key: permit.key
    }
  end

  test "a retired source can report only the original activation, call, attempt and provider", %{
    state: state,
    entry: entry,
    key: key
  } do
    assert {:ok, %{activation_id: "original", participant_id: "agent"}} =
             UsageSource.resolve_clip(state, key)

    {_, [start]} = SpeechToTextSession.accept_samples(entry.usage, 320, @expiry)
    UsageObservations.record_clip(state, key, [start])
    assert_received {:dialer_usage, @expiry, [^start]}

    for different <- [
          %{start | call_id: "other"},
          %{start | capability: :speech_to_speech},
          %{start | attempt_id: "new"},
          %{start | attribution: %{start.attribution | activation_id: "new"}},
          %{start | attribution: %{start.attribution | participant_id: "caller"}},
          %{start | attribution: %{start.attribution | service_interval_id: "new"}},
          %{start | provider: %{start.provider | name: "other"}},
          %{start | provider: %{start.provider | model: "other"}},
          %{start | provider: %{start.provider | integration_id: "caller-stt"}}
        ] do
      UsageObservations.record_clip(state, key, [start, different])
      refute_received {:dialer_usage, _, _}
    end

    UsageObservations.record_clip(state, make_ref(), [start])
    released = %{state | agent_clips: []}
    assert {:error, :unauthorized} = UsageSource.resolve_clip(released, key)
    UsageObservations.record_clip(released, key, [start])
    refute_received {:dialer_usage, _, _}
  end

  test "an unsuccessful clip with no accepted audio cannot manufacture a window or an attempt", %{
    state: state,
    key: key
  } do
    assert ^state = ClipUsage.window(state, key, 1, 200, "early")
    assert ^state = ClipUsage.segment(state, key, 2, 200, "early")
    closed = ClipUsage.finish(state, key, false)
    assert {:error, :unauthorized} = UsageSource.resolve_clip(closed, key)
    refute_received {:dialer_usage, _, _}
  end

  test "duplicate windows and overlapping final evidence do not charge the same audio twice", %{
    state: state,
    entry: entry,
    key: key
  } do
    :ok = ClipPermit.deliver(entry.permit, :binary.copy(<<0, 0>>, 320), fn -> :ok end)
    state = ClipUsage.window(state, key, 1, 21, "measured")
    assert_received {:dialer_usage, @expiry, [started, window]}
    assert window.measurement.unit == :milliseconds
    assert window.measurement.quantity == 21
    assert ^state = ClipUsage.window(state, key, 1, 21, "measured")
    state = ClipUsage.segment(state, key, 2, 21, "final")
    assert ^state = ClipUsage.segment(state, key, 2, 21, "final")
    ClipUsage.finish(state, key, false)
    assert_received {:dialer_usage, @expiry, [final, samples, terminal]}
    assert is_nil(final.measurement)
    assert samples.measurement.unit == :samples
    assert samples.measurement.quantity == 320
    assert terminal.outcome == :cancelled
    assert started.attempt_id == terminal.attempt_id
    refute_received {:dialer_usage, _, _}
  end

  for save? <- [true, false] do
    test "multi-segment fallback measurements honor saving set to #{save?}", %{
      state: state,
      entry: entry,
      key: key
    } do
      :ok = ClipPermit.deliver(entry.permit, :binary.copy(<<0, 0>>, 320), fn -> :ok end)
      state = %{state | agent_clips: [%{entry | status: {:ok, "One. Two."}}]}
      state = ClipUsage.segment(state, key, 1, 8, "one")
      state = ClipUsage.segment(state, key, 2, 12, "two")
      finished = ClipUsage.finish(state, key, unquote(save?))
      assert_received {:dialer_usage, @expiry, observations}
      assert Enum.map(observations, & &1.attempt_id) |> Enum.uniq() == [entry.usage.attempt_id]

      measurements =
        for %{measurement: measurement} <- observations,
            measurement,
            do: {measurement.unit, measurement.quantity}

      assert Enum.filter(measurements, &(elem(&1, 0) == :milliseconds)) == [
               milliseconds: 8,
               milliseconds: 12
             ]

      assert Enum.count(measurements, &(&1 == {:samples, 320})) == 1

      assert Enum.filter(measurements, &(elem(&1, 0) == :characters)) ==
               if(unquote(save?), do: [characters: 9], else: [])

      assert List.last(observations).outcome == :succeeded
      assert List.last(observations).request_id_conflict?
      ClipUsage.finish(finished, key, unquote(save?))
      refute_received {:dialer_usage, _, _}
    end
  end

  test "a window arriving after the final replaces its fallback duration during settlement",
       %{state: state, entry: entry, key: key} do
    :ok = ClipPermit.deliver(entry.permit, <<1, 0>>, fn -> :ok end)
    state = ClipUsage.segment(state, key, 1, 21, "final")
    state = ClipUsage.window(state, key, 2, 19, "reported")
    assert_received {:dialer_usage, @expiry, [_, window]}
    assert window.measurement.quantity == 19
    ClipUsage.finish(state, key, false)
    assert_received {:dialer_usage, @expiry, [final, samples, terminal]}
    assert is_nil(final.measurement)
    assert samples.measurement.unit == :samples
    assert terminal.outcome == :cancelled
    refute_received {:dialer_usage, _, _}
  end
end
