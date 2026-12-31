defmodule Vxpipe.CallEngine.RoomAuthority.SpeechToSpeech.HangupSource do
  @moduledoc """
  The command that can authorize a coordinator hangup while its speech retires.
  Keep only the latest dispatch. A delayed effect cannot borrow the current
  connection or microphone epoch, even if the same agent is active again.
  """
  alias Vxpipe.CallEngine.Command.ContinueAgent
  alias Vxpipe.CallEngine.RoomAuthority.{SpeechReplies, TurnState}

  @derive {Inspect, only: []}
  @enforce_keys [:command, :attachment, :activation, :input]
  defstruct @enforce_keys ++ [evidence: nil]

  def record(
        %{
          speech_to_speech_runtime: %{reply_source: :agent, agent_transcription: binding},
          speech_to_speech_capability: %{pid: owner, input_epoch: epoch},
          text_capability: %{activation_id: activation}
        } = state,
        %{attachment: attachment} = command
      )
      when not is_nil(binding) and is_reference(attachment) do
    source = %__MODULE__{
      command: TurnState.key(command),
      attachment: attachment,
      activation: activation,
      input: {owner, epoch, state.sts_last_input}
    }

    %{state | sts_hangup_source: source}
  end

  # Continuations carry the original attachment in the tool context only.
  # Rotate the command identity without granting a new microphone interval.
  def record(
        %{sts_hangup_source: %{command: {connection, _, id}} = source} = state,
        %ContinueAgent{connection_id: connection, source_command_id: id} = command
      ) do
    %{state | sts_hangup_source: %{source | command: TurnState.key(command)}}
  end

  def record(state, _), do: %{state | sts_hangup_source: nil}

  def caller(
        %{sts_hangup_source: %{command: {_, correlation, id}} = source} = state,
        %{command_id: id, correlation_id: correlation, evidence: evidence}
      ) do
    %{state | sts_hangup_source: %{source | evidence: evidence}}
  end

  def caller(state, _), do: state

  def current?(
        %{
          sts_hangup_source: source,
          speech_to_speech_capability: %{pid: owner, input_epoch: epoch},
          text_capability: %{activation_id: activation}
        } = state,
        %{connection_id: id, attachment: attachment, activation_id: activation} = context,
        %__MODULE__{activation: activation, attachment: attachment} = source
      ) do
    with %{attachment: ^attachment} = connection <- Map.get(state.connections, id),
         true <- source.command == TurnState.key(context),
         true <- current_input?(source.input, owner, epoch, state.sts_last_input),
         true <-
           TurnState.active?(state, context) or
             Map.get(connection, :last_completed_turn) == source.command do
      is_nil(source.evidence) or SpeechReplies.authorized?(state, owner, source.evidence)
    else
      _ -> false
    end
  end

  def current?(_, _, _), do: false

  @doc false
  def current_input?({owner, epoch, input}, owner, epoch, input), do: true
  def current_input?(_, _, _, _), do: false
end
