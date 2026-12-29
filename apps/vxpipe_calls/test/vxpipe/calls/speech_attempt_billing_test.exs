defmodule Vxpipe.Calls.SpeechAttemptBillingTest do
  use ExUnit.Case, async: true
  alias Vxpipe.CallEngine.Provider.SpeechToText.Signal
  alias Vxpipe.CallEngine.Usage.{ProviderContext, SpeechToTextSession}
  alias Vxpipe.Calls.BillingCandidates

  @now ~U[2026-12-29 04:00:00.000Z]

  for {delay, terminal} <- [{1, :failed}, {0, :failed}, {0, :cancelled}] do
    test "STT terminal #{terminal} wins #{delay} ms after acknowledgement, in either delivery order" do
      {session, []} = observe(session(), :connected, "r1", 1)

      {_, [start, last]} =
        SpeechToTextSession.finish(
          session,
          unquote(terminal),
          DateTime.add(@now, unquote(delay), :millisecond)
        )

      assert start.outcome == :in_progress
      assert last.outcome == unquote(terminal)

      outcomes =
        for observations <- [[start, last], [last, start]] do
          assert %{requests: [request]} = candidates(observations)
          assert request.provider.request_id == "r1"
          request.outcome
        end

      assert outcomes == [unquote(terminal), unquote(terminal)]
    end
  end

  test "a measured turn and a session failure in the same millisecond preserve the failure" do
    {session, []} = observe(session(), :connected, "r1", 1)
    {session, [start]} = SpeechToTextSession.accept_input(session, @now)
    {session, []} = observe(session, :turn_started, "r1", 2)
    {session, [delta]} = observe(session, :turn_ended, "r1", 3)
    assert delta.measurement.component == "recognized_audio_duration"
    assert delta.outcome == :succeeded
    {_, [last]} = SpeechToTextSession.finish(session, :failed, @now)

    for records <- [[start, delta, last], [last, delta, start]] do
      assert %{requests: [request]} = candidates(records)
      assert request.outcome == :failed
      assert request.attribution == last.attribution
    end
  end

  test "other capabilities still use source order at equal timestamps" do
    {session, []} = observe(session(), :connected, "r1", 1)
    {_, [start, last]} = SpeechToTextSession.finish(session, :failed, @now)
    records = for record <- [start, last], do: %{record | capability: :text_to_speech}
    assert %{requests: [request]} = candidates(records)
    assert request.outcome == :in_progress
  end

  defp session do
    {:ok, provider} =
      ProviderContext.new(name: "deepgram", model: "flux-general-en", integration_id: "offline")

    identity = %{
      tenant_id: "tenant-1",
      room_id: "room-1",
      incarnation_id: "inc-1",
      participant_id: "caller"
    }

    SpeechToTextSession.start(identity, "stt-attempt-1", "interval-1", "call-1", nil, provider)
  end

  defp observe(session, kind, id, seq) do
    assert kind in Signal.kinds()

    signal = %Signal{
      kind: kind,
      request_id: id,
      provider_sequence: seq,
      provider_turn_index: if(kind != :connected, do: 0),
      text: if(kind in [:transcript_updated, :turn_ended], do: "yes"),
      audio_duration_ms: if(kind == :turn_ended, do: 400)
    }

    SpeechToTextSession.observe_signal(session, signal, false, @now)
  end

  defp candidates(records) do
    assert {:ok, summary} = BillingCandidates.build(records, "tenant-1", "call-1")
    summary
  end
end
