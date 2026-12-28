defmodule Vxpipe.Providers.Google.LiveTranscripts do
  @moduledoc "Match final Live Interactions deltas to caller stops and model audio bursts."
  @derive {Inspect, only: []}
  defstruct open: %{}, retired: MapSet.new()

  def new, do: %__MODULE__{}

  @doc false
  def accept?(false, true), do: true
  def accept?(_, _), do: false

  @doc false
  def attach?("model", true, true), do: true
  def attach?(_, _, _), do: false

  def model_open?(state) do
    Enum.any?(state.open, fn {_, track} -> track.source == "model" and not track.discarded? end)
  end

  # The model's stop can trail the audio gap. Consume final deltas while the
  # burst is active. Caller text still waits for the caller's own stop.
  def take_model(state, active?) do
    candidates =
      for {id, entry} <- state.open,
          entry.text != "",
          attach?(entry.source, active?, not entry.discarded?),
          do: {id, entry}

    case candidates do
      [{id, entry}] ->
        fragment = %{timing: :burst, text: entry.text, continuation?: entry.sent?}
        next = %{entry | text: "", sent?: true}
        {%{state | open: Map.put(state.open, id, next)}, fragment}

      _ ->
        {state, nil}
    end
  end

  def discard(state, source) do
    open =
      Map.new(state.open, fn
        {id, %{source: ^source} = entry} -> {id, %{entry | discarded?: true, text: ""}}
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
    if source == "model" and model_open?(state) do
      {:error, :invalid_transcript}
    else
      entry = %{source: source, text: "", bytes: 0, start: now, sent?: false, discarded?: false}
      {:ok, %{state | open: Map.put(state.open, id, entry)}, :pending}
    end
  end

  defp apply_event(state, %{discarded?: true}, "delta", _, _, _), do: {:ok, state, :pending}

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
       when is_binary(text) and byte_size(text) + entry.bytes <= 65_536 do
    next = %{entry | text: entry.text <> text, bytes: entry.bytes + byte_size(text)}
    {:ok, %{state | open: Map.put(state.open, id, next)}, :pending}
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
