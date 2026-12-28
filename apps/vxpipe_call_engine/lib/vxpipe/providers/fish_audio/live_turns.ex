defmodule Vxpipe.Providers.FishAudio.LiveTurns do
  @moduledoc false
  alias Vxpipe.CallEngine.Speech.Event

  def new, do: %{open: %{}, ended: MapSet.new(), retired: MapSet.new()}

  @doc false
  def admissible?(false, true, true), do: true
  def admissible?(_, _, _), do: false

  def apply_event(state, %{"type" => type, "turn_id" => id} = message)
      when is_binary(id) and byte_size(id) in 1..128 do
    cond do
      MapSet.member?(state.turns.retired, id) ->
        {:ok, state}

      type == "turn.speech_started" and not state.held? ->
        if MapSet.member?(state.turns.ended, id), do: {:ok, state}, else: start(state, id)

      type == "turn.speech_ended" and not state.held? ->
        end_sound(state, id)

      admissible?(
        state.held?,
        type == "turn.committed",
        message["kind"] == "turn"
      ) ->
        commit(state, id, message["text"])

      state.held? or type in ["turn.committed", "turn.dropped", "turn.backchannel"] ->
        close_turn(state, id, "")

      true ->
        {:ok, state}
    end
  end

  def apply_event(_state, _), do: {:error, :invalid_turn}

  # A sound can end without a transcript. Let a later committed event open a
  # new turn unless a hold has invalidated the previous listening interval.
  defp end_sound(%{turns: turns} = state, id) do
    {turn, open} = Map.pop(turns.open, id)
    ended = MapSet.put(turns.ended, id)

    with true <- MapSet.size(ended) <= 4096,
         :ok <- finalize(state.channel, turn, "") do
      {:ok, %{state | turns: %{turns | open: open, ended: ended}}}
    end
  end

  def pause(%{turns: turns} = state) do
    retired =
      turns.retired |> MapSet.union(turns.ended) |> MapSet.union(MapSet.new(Map.keys(turns.open)))

    with true <- MapSet.size(retired) <= 4096,
         :ok <- finalize_open(state.channel, Map.values(turns.open)) do
      {:ok, %{state | turns: %{new() | retired: retired}}}
    end
  end

  defp finalize_open(_, []), do: :ok

  defp finalize_open(channel, [turn | rest]) do
    with :ok <- finalize(channel, turn, ""), do: finalize_open(channel, rest)
  end

  defp start(state, id) do
    turns = state.turns

    cond do
      Map.has_key?(turns.open, id) ->
        {:ok, state}

      map_size(turns.open) >= 16 or MapSet.size(turns.retired) >= 4096 ->
        {:error, :turn_limit}

      true ->
        turn = make_ref()

        with :ok <- Event.emit(state.channel, :speech_started, turn_ref: turn) do
          {:ok, %{state | turns: %{turns | open: Map.put(turns.open, id, turn)}}}
        end
    end
  end

  defp commit(state, id, text) when is_binary(text) and byte_size(text) <= 65_536 do
    with true <- String.valid?(text),
         {:ok, state} <- start(state, id),
         do: close_turn(state, id, text)
  end

  defp commit(_, _, _), do: {:error, :invalid_turn}

  defp close_turn(state, id, text) do
    turns = state.turns
    {turn, open} = Map.pop(turns.open, id)

    with true <- MapSet.size(turns.retired) < 4096,
         :ok <- finalize(state.channel, turn, text) do
      {:ok,
       %{
         state
         | turns: %{
             open: open,
             ended: MapSet.delete(turns.ended, id),
             retired: MapSet.put(turns.retired, id)
           }
       }}
    end
  end

  defp finalize(_, nil, _), do: :ok

  defp finalize(channel, turn, text) do
    with :ok <- Event.emit(channel, :input_transcript, turn_ref: turn, text: text, final: true),
         do:
           Event.emit(channel, :turn_ended,
             turn_ref: turn,
             text: text,
             endpointing: :provider_semantic
           )
  end
end
