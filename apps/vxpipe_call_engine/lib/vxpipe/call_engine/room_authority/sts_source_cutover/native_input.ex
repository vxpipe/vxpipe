defmodule Vxpipe.CallEngine.RoomAuthority.STSSourceCutover.NativeInput do
  @moduledoc false

  alias Vxpipe.CallEngine.Capability.SpeechToText
  alias Vxpipe.CallEngine.SpeechToTextActivitySource
  alias Vxpipe.CallEngine.MediaPolicy.{Authority, Snapshot, SpeechToTextDemand}
  alias Vxpipe.CallEngine.RoomAuthority.{ConnectionLifecycle, State, STTAudioAdmission}

  def bind_audio_origin(connection_id, %State{} = state),
    do: STTAudioAdmission.synchronize(state, connection_id)

  def retire(connection_id, %State{} = state) do
    case Map.get(state.connections, connection_id) do
      %{speech_to_text: %{capability: capability}} = connection ->
        case SpeechToText.input_binding(capability) do
          {:ok, %{reporting: :gap}} ->
            update_cutover(state, nil, false)

          binding ->
            restart(state, connection_id, connection, binding)
        end

      _no_stt ->
        update_cutover(state, nil, true)
    end
  catch
    :exit, _reason -> update_cutover(state, nil, false)
  end

  defp restart(state, connection_id, connection, binding) do
    old_generation =
      case binding do
        {:ok, %{allocation_generation: generation}} -> generation
        _not_ready -> nil
      end

    state = ConnectionLifecycle.release_speech_to_text(connection_id, state)
    current = Map.fetch!(state.connections, connection_id)
    start? = selected?(current.participant_id, state)
    demanded? = demanded?(state, current.participant_id)
    wait? = wait_for_input?(start?, demanded?, is_map(state.source_cutover.retained_input))
    state = update_cutover(state, old_generation, not wait?)

    if start? do
      send(connection.pid, {:vxpipe_startup_speech, connection.room_monitor})
      put_in(state.source_cutover.stt_replacement, :requested)
    else
      state
    end
  end

  # An undemanded recognizer needs no provider session, but the retained
  # microphone still has to attach before the transfer can verify it.
  @doc false
  def wait_for_input?(selected?, demanded?, retained?), do: selected? and (demanded? or retained?)

  defp update_cutover(%State{source_cutover: %{}} = state, old_generation, ready?) do
    update_in(state.source_cutover, fn cutover ->
      %{cutover | old_stt_generation: old_generation, stt_ready?: ready?}
    end)
  end

  defp update_cutover(state, _old_generation, _ready?), do: state

  defp demanded?(%State{} = state, participant_id) do
    agent_id =
      SpeechToTextActivitySource.controller_agent_id(
        state.participant_transfer_runtime.plan,
        participant_id
      )

    case state.media_policy_authority do
      authority when is_pid(authority) ->
        case Authority.snapshot(authority) do
          %Snapshot{} = snapshot ->
            SpeechToTextDemand.required?(snapshot, participant_id, agent_id)

          _unavailable ->
            false
        end

      _absent ->
        false
    end
  catch
    :exit, _reason -> false
  end

  defp selected?(participant_id, %State{participant_transfer_runtime: %{plan: plan}}) do
    Enum.any?(Map.values(plan.participants), fn participant ->
      participant.participant_id == participant_id and
        participant.capabilities.speech_to_text != nil
    end)
  end

  defp selected?(_participant_id, _state), do: false
end
