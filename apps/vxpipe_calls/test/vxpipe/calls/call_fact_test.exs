defmodule Vxpipe.Calls.CallFactTest do
  use ExUnit.Case, async: true

  alias Vxpipe.Calls.CallFact

  test "decodes only supported persisted kind names" do
    assert {:ok, :participant_joined} = CallFact.decode_kind("participant_joined")
    assert {:ok, :usage_observed} = CallFact.decode_kind("usage_observed")

    assert {:ok, :agent_transcript_unavailable} =
             CallFact.decode_kind("agent_transcript_unavailable")

    assert :error = CallFact.decode_kind("future_untrusted_kind")
    assert :error = CallFact.decode_kind(:participant_joined)
  end

  test "an unavailable transcript keeps only a bounded private reason" do
    attrs = [
      id: "gap",
      kind: :agent_transcript_unavailable,
      sequence: 1,
      tenant_key: "tenant",
      call_id: "call",
      room_id: "room",
      incarnation_id: "incarnation",
      occurred_at: ~U[2026-12-30 04:32:00Z],
      source_policy: %{"save_transcripts" => false},
      payload: %{"reason" => "timeout", "text" => "private"}
    ]

    for policy <- [%{}, %{"save_transcripts" => false}, %{"save_transcripts" => true}],
        reason <- ~w(unknown_playback timeout revoked cancelled capacity unavailable) do
      payload = %{"reason" => reason, "text" => "private", "nested" => %{"text" => "private"}}

      assert {:ok, fact} =
               CallFact.new(Keyword.merge(attrs, source_policy: policy, payload: payload))

      assert fact.payload == %{"reason" => reason}
    end

    assert {:ok, other} = CallFact.new(Keyword.put(attrs, :payload, %{"reason" => "untrusted"}))
    assert other.payload == %{"reason" => "unavailable"}
    assert {:error, :invalid_call_fact} = CallFact.new(Keyword.put(attrs, :public_sequence, 1))
  end
end
