defmodule Vxpipe.CallEngine.Speech.TwoWayObservations do
  @moduledoc "Checks what the speech controller reports to the room for one settled turn."

  import ExUnit.Assertions

  def context do
    %{tenant_id: "tenant", call_id: "call", room_id: "room", participant_id: "agent"}
  end

  def replay_completion(capability, sink, token, turn, duration) do
    send(capability, {:vxpipe_audio_playback, sink, token, {:completed, duration}})
    _ = :sys.get_state(capability)
    refute_received {:vxpipe_usage_observations, ^capability, _}
    refute_received {:vxpipe_sts_turn_completed, ^capability, _, ^turn, _}
    refute_received {:vxpipe_sts_agent_transcript, ^capability, _, _, ^turn, _, _, _}
    refute_received {:vxpipe_sts_interrupted, ^capability, _, ^turn, _, _, _}
  end

  def assert_egress(
        capability,
        {provider, model},
        turn,
        outcome,
        duration,
        participant \\ "agent"
      ) do
    assert_receive {:vxpipe_usage_observations, ^capability, [observation]}, 1_000
    assert observation.tenant_id == "tenant"
    assert observation.call_id == "call"
    assert observation.attribution.participant_id == participant
    assert observation.attempt_id == inspect(turn)
    assert observation.provider.name == provider
    assert observation.provider.model == model
    assert observation.capability == :speech_to_speech
    assert observation.outcome == outcome

    assert %{
             component: "egress_audio",
             provenance: :locally_measured,
             mode: :delta,
             status: :final,
             unit: :milliseconds,
             quantity: ^duration
           } = observation.measurement

    observation
  end
end
