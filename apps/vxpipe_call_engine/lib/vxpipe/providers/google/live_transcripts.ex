defmodule Vxpipe.Providers.Google.LiveTranscripts do
  @moduledoc "Keep overlapping Live Interactions transcripts separate until a final stop."
  @derive {Inspect, only: []}
  defstruct open: %{}, retired: MapSet.new()

  def new, do: %__MODULE__{}

  @doc false
  def accept?(false, true), do: true
  def accept?(_, _), do: false

  def discard(state, source) do
    open =
      Map.new(state.open, fn
        {id, %{source: ^source} = entry} -> {id, Map.merge(entry, %{discarded: true, text: ""})}
        pair -> pair
      end)

    %{state | open: open}
  end

  def update(
        state,
        %{"transcript_id" => id, "event_type" => "output.transcript." <> action} = packet,
        now
      ) do
    entry = Map.get(state.open, id)

    retired = MapSet.member?(state.retired, id)
    same_source = is_nil(entry) or Map.get(packet, "source", entry.source) == entry.source

    cond do
      accept?(retired, same_source) -> apply_event(state, entry, action, id, packet, now)
      retired -> {:ok, state, :pending}
      true -> {:error, :invalid_transcript}
    end
  end

  defp apply_event(state, nil, "start", id, %{"source" => source}, now)
       when source in ["user", "model"] and map_size(state.open) < 16 do
    entry = %{source: source, text: "", start: now}
    {:ok, %{state | open: Map.put(state.open, id, entry)}, :pending}
  end

  defp apply_event(state, %{discarded: true}, "delta", _, _, _), do: {:ok, state, :pending}

  defp apply_event(state, %{}, "delta", _, %{"transcription_type" => "interim"}, _),
    do: {:ok, state, :pending}

  defp apply_event(
         state,
         %{} = entry,
         "delta",
         id,
         %{"transcription_type" => "final", "text" => text},
         _
       )
       when is_binary(text) and byte_size(text) + byte_size(entry.text) <= 65_536 do
    {:ok, %{state | open: Map.put(state.open, id, %{entry | text: entry.text <> text})}, :pending}
  end

  defp apply_event(state, %{} = entry, "stop", id, _, now) do
    if MapSet.size(state.retired) < 8192 do
      result =
        case {entry.source, String.trim(entry.text)} do
          {_, ""} -> :pending
          {"user", text} -> {:user, text, entry.start, now}
          {"model", text} -> {:model, text, entry.start, now}
        end

      {:ok, %{state | open: Map.delete(state.open, id), retired: MapSet.put(state.retired, id)},
       result}
    else
      {:error, :transcript_limit}
    end
  end

  defp apply_event(_, _, _, _, _, _), do: {:error, :invalid_transcript}
end
