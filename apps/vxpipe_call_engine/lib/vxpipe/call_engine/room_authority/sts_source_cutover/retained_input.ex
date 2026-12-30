defmodule Vxpipe.CallEngine.RoomAuthority.STSSourceCutover.RetainedInput do
  @moduledoc """
  A controlled caller keeps its transport after the original speech agent
  leaves. Permission changes keep the same recipient and recognizer owner.
  An authorized onward transfer can replace the recognizer while held.
  """

  alias Vxpipe.CallEngine.RoomAuthority.{State, STTAudioAdmission}

  def capture(state, id) do
    with true <- retired?(state),
         {:ok, connection} <- STTAudioAdmission.controlled_source(state, id),
         {recipient, activation, owner} when is_pid(owner) <- State.active_participant(state),
         binding = binding_for(connection, {recipient.participant_id, activation, owner}),
         true <- authorized?(state, id, binding) do
      {:ok, connection, binding}
    else
      _ -> :error
    end
  end

  defp retired?(state) do
    available?(
      is_nil(state.speech_to_speech_capability) and is_nil(state.speech_to_speech_runtime),
      is_nil(state.speech_to_speech_recovery),
      is_nil(state.entry_run)
    )
  end

  @doc false
  def available?(retired?, stable?, after_entry?), do: retired? and stable? and after_entry?

  defp binding_for(connection, recipient) do
    %{
      caller: connection.participant_id,
      connection: connection.pid,
      attachment: connection.room_monitor,
      recipient: recipient,
      input: {connection.speech_to_text.capability, connection.speech_to_text.ingress}
    }
  end

  defp authorized?(%{pending_participant_transfer: nil}, _id, _binding), do: true

  defp authorized?(%{pending_participant_transfer: %{request: request}}, id, binding) do
    request.connection_id == id and request.caller_participant_id == binding.caller and
      binding.recipient ==
        {request.source_participant_id, request.source_activation_id, request.source_capability}
  end

  def promote(state, %{retained_input: %{} = expected, connection_id: id} = cutover) do
    case capture(state, id) do
      {:ok, _, ^expected} when not is_nil(state.pending_participant_transfer) ->
        {:ok, %{cutover | reason: :transfer}}

      _invalid ->
        :error
    end
  end

  def promote(_state, cutover), do: {:ok, cutover}

  def replace(%{retained_input: %{} = retained} = cutover, capability, ingress),
    do: %{cutover | retained_input: %{retained | input: {capability, ingress}}}

  def replace(cutover, _, _), do: cutover

  def current?(state, %{retained_input: %{} = expected, connection_id: id}) do
    with {:ok, connection} <- STTAudioAdmission.controlled_source(state, id),
         ^expected <- binding_for(connection, expected.recipient) do
      same_owner?(state, id, expected)
    else
      _changed -> false
    end
  end

  def current?(_state, _cutover), do: true

  # The transfer replaces its source before release. Its verified graph
  # owns the destination. A rollback must instead restore the same speaker.
  defp same_owner?(%{pending_participant_transfer: nil} = state, id, binding),
    do: match?({:ok, _, ^binding}, capture(state, id))

  defp same_owner?(state, id, binding), do: authorized?(state, id, binding)
end
