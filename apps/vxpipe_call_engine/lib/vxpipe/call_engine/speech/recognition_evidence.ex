defmodule Vxpipe.CallEngine.Speech.RecognitionEvidence do
  @moduledoc false
  alias Vxpipe.CallEngine.Speech.{Channel, Event}

  # An allocation waiting for adoption has no authorized usage owner. Keep its
  # bounded session identifiers behind readiness until its own channel activates.
  def acknowledge(%{ready?: false, allocation: %{consumer: nil}} = state, event) do
    ids = state.pending_ids
    id = event.provider_request_id
    pending = if length(ids) < 2 and id not in ids, do: ids ++ [id], else: ids
    {:ok, %{state | pending_ids: pending}}
  end

  def acknowledge(%{ready?: false} = state, event) do
    Channel.recognizer_acknowledged(state.allocation, event)
    {:ok, state}
  end

  def acknowledge(state, event) do
    with :ok <- emit(state.channel, event.provider_request_id), do: {:ok, state}
  end

  def flush(state) do
    Enum.reduce_while(state.pending_ids, :ok, fn id, _ ->
      case emit(state.channel, id) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp emit(channel, id) do
    case Event.emit(channel, :recognition_acknowledged, provider_request_id: id) do
      result when result in [:ok, :discarded] -> :ok
      error -> error
    end
  end
end
