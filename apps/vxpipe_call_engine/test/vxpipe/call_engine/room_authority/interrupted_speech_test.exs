defmodule Vxpipe.CallEngine.RoomAuthority.InterruptedSpeechTest do
  use ExUnit.Case, async: true
  alias Vxpipe.CallEngine.Archive.{Recorder, Port}
  alias Vxpipe.CallEngine.{LiveInspection, TextToSpeechRequest}
  alias Vxpipe.CallEngine.RoomAuthority.{InterruptedSpeech, State, TurnState}

  test "a late split revises the retained record exactly once without resurrecting history" do
    {state, ref} = pending(true)
    state = InterruptedSpeech.resolve(state, self(), ref, :history_timeout)
    assert state.agent_turns == %{}
    assert state.interrupted_speech.turn == nil
    state = InterruptedSpeech.resolve(state, self(), ref, {:cut, "Quick", :receipt})

    assert_receive {:vxpipe_live_inspection, :record, _,
                    %{
                      kind: :agent_output_delivered,
                      payload: %{"text" => "Quick", "output_id" => "id", "cutoff" => "receipt"}
                    }}

    assert state.interrupted_speech == nil
    assert state.agent_turns == %{}
    assert state == InterruptedSpeech.resolve(state, self(), ref, {:cut, "Quick", :receipt})
    refute_received {:vxpipe_live_inspection, :record, _, _}
  end

  test "a missing or revoked listener never publishes a late split" do
    {state, ref} = pending(true)
    state = InterruptedSpeech.resolve(state, self(), ref, :history_timeout)

    for changed <- [
          %{state | connections: %{}},
          %{state | held_participant_ids: MapSet.new(["caller"])},
          %{state | text_to_speech_capability: nil}
        ] do
      InterruptedSpeech.resolve(changed, self(), ref, {:cut, "Quick", :receipt})
    end

    refute_received {:vxpipe_live_inspection, :record, _, _}
  end

  test "the recording policy removes the spoken text when saving is disabled" do
    {state, ref} = pending(false)
    InterruptedSpeech.resolve(state, self(), ref, {:cut, "Quick", :receipt})

    assert_receive {:vxpipe_live_inspection, :record, _,
                    %{kind: :agent_output_delivered, payload: payload}}

    refute Map.has_key?(payload, "text")
  end

  test "a receipt timeout preserves the prior part and a later reply only corrects the archive" do
    {state, ref} = pending(true, {:cut, "Quick", :playback})
    state = InterruptedSpeech.resolve(state, self(), ref, :history_timeout)
    assert state.interrupted_speech.turn == nil

    assert_receive {:vxpipe_live_inspection, :record, _,
                    %{payload: %{"text" => "Quick", "cutoff" => "playback"}}}

    state = InterruptedSpeech.resolve(state, self(), ref, {:cut, "Quick brown", :receipt})
    assert state.agent_turns == %{}

    assert_receive {:vxpipe_live_inspection, :record, _,
                    %{payload: %{"text" => "Quick brown", "cutoff" => "receipt"}}}

    refute_received {:vxpipe_live_inspection, :record, _, _}
  end

  test "a missing final receipt never archives the completed prefix twice" do
    fallback = {:cut, "Quick", :playback}
    {state, ref} = pending(true, fallback)
    state = InterruptedSpeech.resolve(state, self(), ref, :history_timeout)
    assert_received {:vxpipe_live_inspection, :record, _, %{payload: %{"text" => "Quick"}}}
    assert %{interrupted_speech: nil} = InterruptedSpeech.resolve(state, self(), ref, fallback)
    refute_received {:vxpipe_live_inspection, :record, _, _}
  end

  test "only the bound renderer can report a completed prefix during a failure" do
    alias Vxpipe.CallEngine.RoomAuthority
    {state, _ref} = pending(true)
    pending = state.interrupted_speech
    request = pending.request
    state = TurnState.replace(%{state | interrupted_speech: nil}, request, pending.turn)
    event = {:vxpipe_tts_partial, self(), request, {:cut, "Quick", :playback}}
    retired = %{state | text_to_speech_capability: nil}
    assert {:noreply, ^retired} = RoomAuthority.handle_info(event, retired)
    refute_received {:vxpipe_live_inspection, :record, _, _}
    assert {:noreply, state} = RoomAuthority.handle_info(event, state)
    assert TurnState.get(state, request).supported_segments == [{"id", "Quick"}]

    assert_receive {:vxpipe_live_inspection, :record, _,
                    %{payload: %{"text" => "Quick", "cutoff" => "playback"}}}
  end

  defp pending(save, fallback \\ nil) do
    id = %{tenant_id: "tenant", room_id: "room", call_id: "call", incarnation_id: "inc"}
    port = Port.new(nil, LiveInspection.Port.new(self(), 4), id, %{"save_transcripts" => save})

    request = %TextToSpeechRequest{
      tenant_id: "tenant",
      room_id: "room",
      incarnation_id: "inc",
      participant_id: "agent",
      source_participant_id: "caller",
      connection_id: "leg",
      command_id: "cmd",
      correlation_id: "corr",
      output_id: "id",
      text: "Quick brown",
      output_sink: self()
    }

    state =
      struct(State,
        archive_recorder: %Recorder{port: port, participant_activations: %{"agent" => "a"}},
        connections: %{"leg" => %{participant_id: "caller", output_sink: self()}},
        text_capability: %{pid: self()},
        text_to_speech_capability: %{pid: self()}
      )

    turn = %{command: request, speech_requests: %{"id" => request}, supported_segments: []}
    state = TurnState.replace(state, request, turn)
    ref = make_ref()
    pending = if fallback, do: {:pending, ref, fallback}, else: {:pending, ref}
    state = InterruptedSpeech.capture(state, [{request, 120, pending}])
    assert :pending == InterruptedSpeech.settle(state, request)
    {%{state | agent_turns: %{}}, ref}
  end
end
