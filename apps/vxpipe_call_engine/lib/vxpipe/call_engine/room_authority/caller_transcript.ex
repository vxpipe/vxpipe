defmodule Vxpipe.CallEngine.RoomAuthority.CallerTranscript do
  @moduledoc "Applies the plan's caller choice at the room boundary."

  alias Vxpipe.CallEngine.Capability.SpeechToText
  alias Vxpipe.CallEngine.MediaPolicy.{Effective, Snapshot}
  alias Vxpipe.CallEngine.RoomAuthority.{SpeechReplies, State}
  alias Vxpipe.CallEngine.RoomAuthority.SpeechToSpeech.Evidence
  alias Vxpipe.CallEngine.Speech.ResponsePath

  def source(state, runtime, human_id) do
    ResponsePath.caller_source(
      pin(state),
      reply_source(runtime),
      not is_nil(Map.get(state.speech_to_text_runtime, human_id))
    )
  end

  defp reply_source(%{reply_source: :agent}), do: :agent
  defp reply_source(_), do: :provider

  defp pin(%{participant_transfer_runtime: %{plan: %{transcript_sources: %{caller: source}}}}),
    do: source

  defp pin(_), do: nil

  def recipient(
        %{speech_to_speech_capability: %{participant_id: agent, connection_id: id}} = state,
        id
      ) do
    if pin(state) == :human_stt, do: agent
  end

  def recipient(
        %{speech_to_speech_runtime: nil, text_capability: %{participant_id: agent}} = state,
        _
      ) do
    if selected?(state), do: agent
  end

  def recipient(_, _), do: nil

  def selected?(state), do: pin(state) == :human_stt

  def permitted?(
        %{text_capability: %{participant_id: agent}},
        %{evidence: %{source: :human_stt}},
        recipients
      ),
      do: match?(%MapSet{}, recipients) and MapSet.member?(recipients, agent)

  def permitted?(_, _, _), do: true

  def reply_recipient(
        %{
          speech_to_speech_runtime: %{reply_source: :agent},
          speech_to_speech_capability: %{participant_id: agent, connection_id: id},
          text_capability: %{participant_id: agent}
        } = state,
        id
      ) do
    if pin(state) == :human_stt, do: agent
  end

  def reply_recipient(_, _), do: nil

  # Native input uses the same room acknowledgment for providers that reseed.
  def published(
        %{sts_last_input: id, speech_to_speech_capability: %{pid: pid}} = state,
        %{command_id: id, final: true} = event
      ) do
    if recipient(state, event.connection_id) do
      send(
        pid,
        {:vxpipe_sts_published_history, self(), {:caller, event.text}}
      )
    end

    state
  end

  def published(state, _), do: state

  # An STT turn may outlive both an attachment and an agent activation. Its
  # authority is fixed at onset, even if a later activation uses the same model.
  def capture(state, id, signal) do
    if pin(state) == :human_stt do
      connection = Map.fetch!(state.connections, id)

      %{
        source: :human_stt,
        connection_id: id,
        attachment: connection.attachment,
        participant_id: connection.participant_id,
        capability: connection.speech_to_text.capability,
        generation: signal.allocation_generation,
        turn_ref: signal.turn_ref,
        transcript_interval: signal.policy_revision,
        activation: activation(state),
        audio_interval: audio_interval(state, connection.participant_id)
      }
    end
  end

  defp audio_interval(state, human) do
    case Evidence.policy_snapshot(state) do
      %Snapshot{} = policy -> Snapshot.interval(policy, :audio_input, human)
      _ -> nil
    end
  end

  defp activation(%{speech_to_speech_capability: %{pid: owner} = binding}),
    do: {:speech, owner, binding.participant_id, binding.activation_id, binding.input_epoch}

  defp activation(%{
         text_capability: %{pid: pid, participant_id: agent, activation_id: activation}
       }),
       do: {:text, pid, agent, activation}

  defp activation(_), do: nil

  def current?(_, nil), do: true

  def current?(state, evidence), do: current?(state, evidence, Evidence.policy_snapshot(state))

  defp current?(state, evidence, policy) do
    with %{attachment: attachment, participant_id: human, speech_to_text: %{capability: stt}} =
           connection <-
           Map.get(state.connections, evidence.connection_id),
         false <- Map.get(connection, :speech_recovery) == :closing,
         true <- attachment == evidence.attachment and human == evidence.participant_id,
         true <- stt == evidence.capability and activation(state) == evidence.activation,
         false <- State.conversation_held?(state, human),
         %Snapshot{} <- policy do
      evidence.audio_interval == Snapshot.interval(policy, :audio_input, human) and
        evidence.transcript_interval == Snapshot.interval(policy, :speech_to_text, human)
    else
      _ -> false
    end
  end

  def authorized_final?(state, owner, evidence) do
    with {:speech, ^owner, agent, activation, epoch} when is_reference(epoch) <-
           evidence.activation,
         %{participant_id: ^agent, activation_id: ^activation} <- state.text_capability,
         ^agent <- reply_recipient(state, evidence.connection_id),
         {id, %{speech_to_text: %{capability: stt}}} <- Evidence.agent_connection(state),
         true <- id == evidence.connection_id and stt == evidence.capability,
         {:ok, %{allocation_generation: generation}} when is_reference(generation) <-
           SpeechToText.input_binding(stt),
         true <- generation == evidence.generation,
         %Snapshot{} = policy <- Evidence.policy_snapshot(state),
         true <- current?(state, evidence, policy) do
      MapSet.member?(policy.present_participant_ids, agent) and
        MapSet.member?(policy.present_participant_ids, evidence.participant_id) and
        Effective.transcript_route_permitted?(policy.effective, evidence.participant_id, agent)
    else
      _ -> false
    end
  catch
    :exit, _ -> false
  end

  def committed(state, turn) do
    SpeechReplies.committed(state, turn.turn_ref, %{
      permitted_final?: state.sts_last_input == turn.command_id,
      command_id: turn.command_id,
      correlation_id: turn.id,
      last_text: turn.last_text,
      evidence: turn.evidence
    })
  end
end
