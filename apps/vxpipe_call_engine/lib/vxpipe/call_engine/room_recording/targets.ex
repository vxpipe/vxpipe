defmodule Vxpipe.CallEngine.RoomRecording.Targets do
  @moduledoc "Resolves recording targets against the pinned media participants."

  def selected?(targets, id) do
    Enum.any?(targets, fn
      {:individual_tracks, ids} -> id in ids
      _other -> false
    end)
  end

  def resolve(participants, settings) do
    if Keyword.get(settings, :enabled, false) do
      resolve_targets(Keyword.get(settings, :targets), participants)
    else
      {:ok, []}
    end
  end

  defp resolve_targets(targets, participants) when is_list(targets) and targets != [] do
    result =
      Enum.reduce_while(targets, {:ok, []}, fn target, {:ok, targets} ->
        case resolve_target(target, participants) do
          {:ok, target} -> {:cont, {:ok, targets ++ [target]}}
          :error -> {:halt, {:error, :invalid_recording_targets}}
        end
      end)

    with {:ok, targets} <- result,
         true <- length(targets) == length(Enum.uniq(targets)),
         true <- Enum.count(targets, &match?({:individual_tracks, _ids}, &1)) <= 1 do
      {:ok, targets}
    else
      _invalid -> {:error, :invalid_recording_targets}
    end
  end

  defp resolve_targets(_targets, _participants), do: {:error, :invalid_recording_targets}

  defp resolve_target(:room_track, _participants), do: {:ok, :room_track}

  defp resolve_target(:individual_tracks, participants) do
    {:ok,
     {:individual_tracks,
      participants
      |> Map.values()
      |> Enum.map(& &1.participant_id)
      |> Enum.sort()}}
  end

  defp resolve_target({:individual_participants, keys}, participants) when is_list(keys) do
    if unique_nonempty?(keys) and
         Enum.all?(keys, &Map.has_key?(participants, &1)) do
      {:ok, {:individual_tracks, Enum.map(keys, &Map.fetch!(participants, &1).participant_id)}}
    else
      :error
    end
  end

  defp resolve_target({:individual_tracks, ids} = target, participants) when is_list(ids) do
    pinned =
      MapSet.new(participants, fn {_key, participant} ->
        participant.participant_id
      end)

    if unique_nonempty?(ids) and Enum.all?(ids, &MapSet.member?(pinned, &1)),
      do: {:ok, target},
      else: :error
  end

  defp resolve_target(_target, _participants), do: :error

  defp unique_nonempty?(values), do: values != [] and length(values) == length(Enum.uniq(values))
end
