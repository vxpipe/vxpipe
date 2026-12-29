defmodule Vxpipe.Calls.STTRequestConflictTest do
  use ExUnit.Case, async: true

  alias Vxpipe.CallEngine.Provider.SpeechToText.Signal
  alias Vxpipe.CallEngine.Usage.{ArchiveProjection, ProviderContext, SpeechToTextSession}

  alias Vxpipe.Calls.{
    CallFact,
    Principal,
    TestBillingLookup,
    TestUsageRepository,
    UsageObservationProjection
  }

  @now ~U[2026-12-29 04:00:00.000Z]

  for {connected, input?, next, final, expected} <- [
        {"r1", false, "r2", nil, :conflict},
        {nil, true, "r1", "r2", :conflict},
        {"r1", true, "r2", "r1", :conflict},
        {"r1", true, "r1", "r2", :conflict},
        {nil, true, "r1", "r1", :eligible},
        {nil, true, nil, nil, :missing}
      ] do
    test "billing after #{inspect({connected, input?, next, final})} is #{expected}" do
      {session, []} = observe(session(), :connected, unquote(connected), 1)

      {session, input} =
        if unquote(input?),
          do: SpeechToTextSession.accept_input(session, @now),
          else: {session, []}

      {session, first} = observe(session, :turn_started, unquote(next), 2)
      {session, second} = observe(session, :transcript_updated, unquote(final), 3)
      {_, terminal} = SpeechToTextSession.finish(session, :failed, DateTime.add(@now, 1))
      [start, last] = input ++ first ++ second ++ terminal
      if unquote(input?), do: assert(start.provider.request_id == unquote(connected))
      report = report([start, last])
      assert report.candidate_count == 1

      assert {report.lookup_count, report.unavailable_count, report.missing_reference_count} ==
               expected_counts(unquote(expected))

      if unquote(expected) == :eligible do
        assert_received {:billing_lookup_started, _, %{provider: %{request_id: "r1"}}}
      end

      refute_received {:billing_lookup_started, _, _}
    end
  end

  defp expected_counts(:conflict), do: {0, 1, 0}
  defp expected_counts(:eligible), do: {1, 0, 0}
  defp expected_counts(:missing), do: {0, 0, 1}

  defp report(records) do
    observations =
      Enum.with_index(records, 1)
      |> Enum.map(fn {record, sequence} ->
        assert {:ok, fact} =
                 CallFact.new(
                   ArchiveProjection.attributes(record) ++
                     [
                       kind: :usage_observed,
                       tenant_key: "tenant-1",
                       call_id: "call-1",
                       room_id: "room-1",
                       incarnation_id: "inc-1",
                       source_policy: %{},
                       sequence: sequence
                     ]
                 )

        assert {:ok, restored} = UsageObservationProjection.project(fact)
        restored
      end)

    repo =
      start_supervised!(
        {TestUsageRepository,
         tenant_key: "tenant-1", call_id: "call-1", observations: observations}
      )

    principal = %Principal{
      tenant_key: "tenant-1",
      api_key_id: "test",
      scopes: MapSet.new([:calls])
    }

    assert {:ok, report} =
             Vxpipe.Calls.enrich_usage_billing(principal, "call-1",
               usage_repository: TestUsageRepository.repository(repo),
               billing_lookup: {TestBillingLookup, %{owner: self(), response: {:ok, :pending}}}
             )

    report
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
end
