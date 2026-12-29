defmodule Vxpipe.CallEngine.Speech.STTSegments do
  @moduledoc """
  Turns ordered, independently keyed segments into native transcript revisions.
  A completed key cannot be revised. In local endpointing mode the wrapper owns
  aggregation and needs a fresh reference for each segment. Otherwise a matching
  pause closes the cumulative turn. Keys never become request or sequence IDs.
  """
  @derive {Inspect, only: [:key, :closed]}
  defstruct [:turn, :key, :closed, committed: "", text: "", local?: false]

  @type input :: {:segment, non_neg_integer(), binary(), boolean()} | {:pause, non_neg_integer()}

  def accept(state, {:segment, key, text, final?})
      when is_integer(key) and key >= 0 and is_binary(text) and is_boolean(final?) do
    cond do
      retired?(key, state.closed) ->
        {:ok, state, []}

      state.key != nil and key < state.key ->
        {:ok, state, []}

      state.key != nil and key > state.key and state.local? ->
        revise(%__MODULE__{local?: true, closed: state.key}, key, text, final?)

      state.key != nil and key > state.key ->
        {:error, :unfinished_segment}

      true ->
        revise(state, key, text, final?)
    end
  end

  def accept(state, {:pause, key}) when is_integer(key) and key >= 0 do
    if end_turn?(state.local?, state.turn, state.key, state.closed, key),
      do: finish(state, []),
      else: {:ok, state, []}
  end

  def accept(_, _), do: {:error, :invalid_segment}

  @doc false
  def end_turn?(false, turn, nil, key, key) when turn != nil, do: true
  def end_turn?(_, _, _, _, _), do: false

  @doc false
  def retired?(_key, nil), do: false
  def retired?(key, closed), do: key <= closed

  defp revise(state, key, text, final?) do
    turn = state.turn || make_ref()

    text =
      case String.trim(text) do
        "" -> state.text
        words -> String.trim(state.committed <> " " <> words)
      end

    start = if state.turn, do: [], else: [{:speech_started, [turn_ref: turn]}]
    messages = start ++ [{:transcript, [turn_ref: turn, text: text]}]
    state = %{state | turn: turn, text: text}

    cond do
      not final? -> {:ok, %{state | key: key}, messages}
      state.local? -> finish(%{state | closed: key}, messages)
      true -> {:ok, %{state | key: nil, closed: key, committed: text}, messages}
    end
  end

  defp finish(state, messages) do
    fields = [turn_ref: state.turn, text: state.text, endpointing: :provider_gap]
    next = %__MODULE__{local?: state.local?, closed: state.closed}
    {:ok, next, messages ++ [{:turn_ended, fields}]}
  end
end
