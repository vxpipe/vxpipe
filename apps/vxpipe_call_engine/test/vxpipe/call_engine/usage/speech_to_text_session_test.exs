defmodule Vxpipe.CallEngine.Usage.SpeechToTextSessionTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Provider.SpeechToText.Signal
  alias Vxpipe.CallEngine.Usage.{ProviderContext, SpeechToTextSession}

  @observed_at ~U[2026-09-12 01:30:00.123Z]

  test "a cancelled clip reports the exact accepted samples separately from native windows" do
    alias Vxpipe.CallEngine.Usage.Settlement

    attempt = session()

    attempt = %{
      attempt
      | identity: %{attempt.identity | participant_id: "agent"},
        activation_id: "activation-agent"
    }

    {attempt, [started]} = SpeechToTextSession.accept_samples(attempt, 16_000, @observed_at)
    {attempt, []} = SpeechToTextSession.accept_samples(attempt, 16_333, @observed_at)
    {attempt, [window]} = SpeechToTextSession.observe_window(attempt, 4, 400, "id", @observed_at)
    {^attempt, []} = SpeechToTextSession.observe_window(attempt, 4, 400, "id", @observed_at)
    {ended, [samples, terminal]} = SpeechToTextSession.finish(attempt, :cancelled, @observed_at)

    assert started.outcome == :in_progress
    assert samples.attempt_id == window.attempt_id
    assert samples.attribution.participant_id == "agent"
    assert samples.attribution.activation_id == "activation-agent"
    assert samples.attribution.service_interval_id == "service-interval-1"

    assert %{
             component: "submitted_audio_samples",
             unit: :samples,
             quantity: 16_333,
             provenance: :locally_measured
           } = samples.measurement

    assert %{
             component: "recognized_audio_duration",
             unit: :milliseconds,
             quantity: 400,
             provenance: :provider_reported
           } = window.measurement

    assert terminal.outcome == :cancelled
    assert terminal.measurement == nil

    assert {:ok, settlement} = Settlement.derive([started, window, samples, terminal])
    assert {:ok, 16_333} = Settlement.total(settlement, :samples)
    assert {:ok, 400} = Settlement.total(settlement, :milliseconds)

    assert {^ended, []} = SpeechToTextSession.accept_samples(ended, 16_338, @observed_at)
    assert {^ended, []} = SpeechToTextSession.finish(ended, :succeeded, @observed_at)
  end

  test "replayed and stale sample totals cannot inflate a failed clip without provider evidence" do
    {attempt, [_]} = SpeechToTextSession.accept_samples(session(), 320, @observed_at)
    assert {^attempt, []} = SpeechToTextSession.accept_samples(attempt, 320, @observed_at)
    assert {^attempt, []} = SpeechToTextSession.accept_samples(attempt, 160, @observed_at)
    assert {_, [samples, terminal]} = SpeechToTextSession.finish(attempt, :failed, @observed_at)
    assert %{quantity: 320, unit: :samples} = samples.measurement
    assert terminal.measurement == nil
    assert terminal.outcome == :failed
  end

  test "a silent job with no submitted audio cannot fabricate an attempt or billable amount" do
    attempt = session()
    assert {^attempt, []} = SpeechToTextSession.accept_samples(attempt, 0, @observed_at)
    assert {_, []} = SpeechToTextSession.finish(attempt, :failed, @observed_at)
  end

  test "window delivery is idempotent and cannot revive an ended allocation" do
    {session, [_, measured]} =
      SpeechToTextSession.observe_window(session(), 4, 400, "id", @observed_at)

    assert measured.measurement.quantity == 400

    assert {^session, []} =
             SpeechToTextSession.observe_window(session, 4, 400, "id", @observed_at)

    assert {^session, []} =
             SpeechToTextSession.observe_window(session, 3, 400, "stale", @observed_at)

    {closed, [_]} = SpeechToTextSession.finish(session, :failed, @observed_at)

    assert {^closed, []} =
             SpeechToTextSession.observe_window(closed, 5, 600, "late", @observed_at)
  end

  test "counts only a final turn and retains provider audio duration and identifiers" do
    session = session()

    {session, []} =
      SpeechToTextSession.observe_signal(
        session,
        signal(:connected, 0, request_id: "provider-request-1"),
        true,
        @observed_at
      )

    {session, [started]} =
      SpeechToTextSession.observe_signal(
        session,
        signal(:transcript_updated, 1,
          provider_turn_index: 7,
          text: "Hello",
          audio_duration_ms: 900
        ),
        true,
        @observed_at
      )

    assert started.outcome == :in_progress
    assert started.measurement == nil
    assert started.source_sequence == 0
    assert started.attribution.service_interval_id == "service-interval-1"

    {session, observations} =
      SpeechToTextSession.observe_signal(
        session,
        signal(:turn_ended, 2,
          provider_turn_index: 7,
          text: "Hello 👋",
          audio_duration_ms: 1_250
        ),
        true,
        @observed_at
      )

    assert [audio, text] = Enum.sort_by(observations, & &1.measurement.component)

    assert audio.measurement.component == "recognized_audio_duration"
    assert audio.measurement.unit == :milliseconds
    assert audio.measurement.quantity == 1_250
    assert audio.measurement.mode == :delta
    assert audio.measurement.status == :final
    assert audio.measurement.provenance == :provider_reported

    assert text.measurement.component == "recognized_text_characters"
    assert text.measurement.unit == :characters
    assert text.measurement.quantity == 7
    assert text.measurement.mode == :delta
    assert text.measurement.status == :final
    assert text.measurement.provenance == :locally_measured

    assert Enum.all?(observations, fn observation ->
             observation.capability == :speech_to_text and
               observation.outcome == :succeeded and
               observation.attempt_id == "stt-attempt-1" and
               observation.call_id == "call-usage" and
               observation.tenant_id == "tenant-usage" and
               observation.provider.request_id == "provider-request-1" and
               observation.source_sequence == 2 and
               observation.attribution.participant_id == "participant-caller" and
               observation.attribution.activation_id == nil and
               observation.attribution.service_interval_id == "service-interval-1"
           end)

    {session, repeated} =
      SpeechToTextSession.observe_signal(
        session,
        signal(:turn_ended, 3,
          provider_turn_index: 7,
          text: "Hello again",
          audio_duration_ms: 2_000
        ),
        true,
        @observed_at
      )

    assert repeated == []
    refute inspect(session) =~ "Hello"
  end

  test "does not retain a character count when transcript storage is denied" do
    {session, observations} =
      session()
      |> SpeechToTextSession.observe_signal(
        signal(:turn_ended, 1,
          request_id: "provider-request-2",
          provider_turn_index: 0,
          text: "private words",
          audio_duration_ms: 640
        ),
        false,
        @observed_at
      )

    assert [started, observation] = observations
    assert started.outcome == :in_progress
    assert started.measurement == nil
    assert observation.measurement.component == "recognized_audio_duration"
    assert observation.measurement.quantity == 640
    refute inspect(session) =~ "private words"
  end

  test "retains a proven failed provider session once without inventing measurements" do
    {session, []} =
      SpeechToTextSession.observe_signal(
        session(),
        signal(:connected, 0, request_id: "provider-request-failed"),
        true,
        @observed_at
      )

    {session, [started, observation]} =
      SpeechToTextSession.finish(session, :failed, @observed_at)

    assert started.outcome == :in_progress
    assert started.measurement == nil
    assert started.observed_at == @observed_at
    assert started.source_sequence == 0
    assert observation.outcome == :failed
    assert observation.measurement == nil
    assert observation.source_sequence == nil
    assert observation.provider.request_id == "provider-request-failed"
    assert observation.attribution.service_interval_id == "service-interval-1"

    assert {^session, []} = SpeechToTextSession.finish(session, :failed, @observed_at)

    assert {_session, []} =
             session()
             |> SpeechToTextSession.finish(:failed, @observed_at)
  end

  test "cancelling an unused session without provider evidence emits nothing" do
    assert {_, []} = SpeechToTextSession.finish(session(), :cancelled, @observed_at)
  end

  defp session do
    SpeechToTextSession.start(
      %{
        tenant_id: "tenant-usage",
        room_id: "room-usage",
        incarnation_id: "incarnation-usage",
        participant_id: "participant-caller"
      },
      "stt-attempt-1",
      "service-interval-1",
      "call-usage",
      nil,
      provider_context()
    )
  end

  defp provider_context do
    assert {:ok, provider} =
             ProviderContext.new(
               name: "deepgram",
               integration_id: "primary-stt",
               model: "flux-general-en"
             )

    provider
  end

  defp signal(kind, sequence, options) do
    struct!(Signal, [kind: kind, provider_sequence: sequence] ++ options)
  end
end
