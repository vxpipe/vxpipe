defmodule Vxpipe.CallEngine.ConnectionSpeechPreparation do
  @moduledoc false

  alias Vxpipe.CallEngine.Capability.SpeechToText.ConnectionTree
  alias Vxpipe.CallEngine.{Error, ParticipantCapabilitySupervisor, PlanStartup}
  alias Vxpipe.CallEngine.Speech.{Offering, Offerings}

  @supervisor Vxpipe.CallEngine.ReadinessTaskSupervisor

  def select(connection, state) do
    id = connection.participant_id

    if participant = planned_human(id, state.participant_transfer_runtime) do
      :ok = ConnectionTree.reserve(connection.attachment)
      owner = Map.get(state.participant_supervisors, id)
      {:planned, state.participant_transfer_runtime, participant, owner, connection.attachment}
    end
  end

  def authorize(participant_id, state) do
    if source_taken?(participant_id, state) do
      {:error,
       Error.new(
         :stt_source_already_attached,
         "This participant already has a microphone attached for speech recognition."
       )}
    else
      :ok
    end
  end

  def cancel(%{admission: :main, attachment: attachment} = connection) do
    :ok = ConnectionTree.release(attachment)

    if is_nil(connection.speech_to_text),
      do: ParticipantCapabilitySupervisor.stop_unbound_speech_to_text(attachment),
      else: :ok
  end

  def cancel(_connection), do: :ok

  # Reserve from admission, before asynchronous credential resolution and binding.
  defp source_taken?(participant_id, state) do
    existing =
      Enum.any?(state.connections, fn {_, source} ->
        source.participant_id == participant_id
      end)

    conflicts?(
      existing,
      remote?(planned_human(participant_id, state.participant_transfer_runtime))
    )
  end

  @doc false
  def conflicts?(same_participant?, remote?), do: same_participant? and remote?

  defp remote?(nil), do: false

  defp remote?(participant) do
    case Offerings.select(participant.capabilities.speech_to_text) do
      {:ok, _, %Offering{protocol: protocol}, _} -> protocol.speech_protocol().transport != :local
      _ -> true
    end
  end

  defp planned_human(_participant_id, nil), do: nil

  defp planned_human(participant_id, runtime) do
    Enum.find(Map.values(runtime.plan.participants), fn participant ->
      participant.kind == :human and participant.participant_id == participant_id and
        participant.capabilities.speech_to_text != nil
    end)
  end

  def run(plan, participant, options, timeout) when is_integer(timeout) and timeout > 0 do
    task =
      Task.Supervisor.async(@supervisor, fn ->
        PlanStartup.connection_speech_to_text(plan, participant, options)
      end)

    case Task.yield(task, timeout) do
      {:ok, result} ->
        result

      _failed_or_expired ->
        _ = Task.shutdown(task, :brutal_kill)
        {:error, :unavailable}
    end
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  def run(_plan, _participant, _options, _timeout), do: {:error, :unavailable}
end
