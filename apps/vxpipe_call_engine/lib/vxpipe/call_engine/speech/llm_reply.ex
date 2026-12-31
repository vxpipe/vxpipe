defmodule Vxpipe.CallEngine.Speech.LLMReply do
  @moduledoc """
  Participant-local contract for speech sessions that delegate reasoning to an agent.

  The room admits authorized caller turns or openings. Only the agent's ordered
  speaker stream may produce speech commands. Provider receipts and local
  playback are independent terminal observations on the same reply timeline.
  """

  @derive {Inspect, only: [:phase, :sequence]}
  @enforce_keys [:generation]
  defstruct [
    :generation,
    :reply,
    :phase,
    :receipt,
    :played,
    finished?: false,
    sequence: 0,
    text: "",
    turns: MapSet.new()
  ]

  @opaque t :: %__MODULE__{}
  @type command :: {:speak, reference(), String.t()} | {:finish | :cancel, reference()}
  @type effect ::
          command()
          | {:infer, reference(), reference(), String.t() | :generated}
          | {:settle, reference(), String.t() | nil}
          | :waiting
  @type result :: {:ok, t(), effect()} | :ignored | {:error, atom()}

  @max_turns 4096
  @max_bytes 65_536

  def new(generation) when is_reference(generation), do: %__MODULE__{generation: generation}

  @spec admitted?(t(), reference()) :: boolean()
  def admitted?(state, turn), do: MapSet.member?(state.turns, turn)

  @spec admit(t(), reference(), term(), reference(), atom(), term()) :: result()
  def admit(%{generation: generation} = state, generation, turn, context, kind, text)
      when kind in [:fixed, :generated, :committed] and is_reference(context) and
             is_reference(turn) do
    cond do
      admitted?(state, turn) -> :ignored
      kind != :generated and not valid_text?(text) -> :ignored
      state.reply != nil -> {:error, :awaiting_settlement}
      MapSet.size(state.turns) >= @max_turns -> {:error, :turn_limit}
      true -> begin_reply(state, turn, context, kind, text)
    end
  end

  def admit(_, _, _, _, _, _), do: :ignored

  defp valid_text?(text) do
    is_binary(text) and byte_size(text) <= @max_bytes and String.valid?(text) and
      String.trim(text) != ""
  end

  defp begin_reply(state, turn, context, kind, text) do
    reply = make_ref()
    state = %{state | turns: MapSet.put(state.turns, turn), reply: reply, phase: :open}

    case kind do
      :fixed -> {:ok, %{state | text: text, phase: :fixed}, {:speak, reply, text}}
      :generated -> {:ok, state, {:infer, reply, context, :generated}}
      :committed -> {:ok, state, {:infer, reply, context, text}}
    end
  end

  @doc false
  def writable?(true, :open, :speaker), do: true
  def writable?(_, _, _), do: false

  @spec append(t(), reference(), pos_integer(), atom(), term()) :: result()
  def append(state, reply, sequence, role, text)
      when is_integer(sequence) and is_binary(text) and text != "" do
    cond do
      not writable?(reply == state.reply, state.phase, role) ->
        :ignored

      sequence <= state.sequence ->
        :ignored

      sequence != state.sequence + 1 ->
        {:error, :out_of_order}

      byte_size(text) + byte_size(state.text) > @max_bytes ->
        {:error, :reply_limit}

      not String.valid?(text) ->
        {:error, :invalid_text}

      true ->
        next = %{state | sequence: sequence, text: state.text <> text}
        {:ok, next, {:speak, reply, text}}
    end
  end

  def append(_, _, _, _, _), do: :ignored

  @doc false
  def unspoken?(:open, 0), do: true
  def unspoken?(_, _), do: false

  @spec abandon(t(), reference()) :: {:ok, t()} | :ignored
  def abandon(%{reply: reply} = state, reply) do
    if unspoken?(state.phase, state.sequence),
      do: {:ok, %{new(state.generation) | turns: state.turns}},
      else: :ignored
  end

  def abandon(_, _), do: :ignored

  @spec finish(t(), reference()) :: result()
  def finish(%{reply: reply, phase: phase} = state, reply) when phase in [:open, :fixed],
    do: {:ok, %{state | phase: :finished, finished?: true}, {:finish, reply}}

  def finish(_, _), do: :ignored

  @spec interrupt(t(), reference()) :: result()
  def interrupt(%{reply: reply, phase: phase} = state, reply)
      when phase in [:open, :fixed, :finished, :awaiting_playback],
      do: {:ok, %{state | phase: :cancelled}, {:cancel, reply}}

  def interrupt(_, _), do: :ignored

  @doc "Settle an independent transcript or gap for exactly this reply."
  @spec recognized(t(), reference(), String.t() | nil) :: result()
  def recognized(%{reply: reply, receipt: nil} = state, reply, text) when is_reference(reply) do
    # Stop accepting new text, but let the room interrupt a still-streaming
    # inference before reporting the terminal playback observation.
    words = if valid_text?(text), do: text
    phase = if state.phase in [:open, :fixed], do: :awaiting_playback, else: state.phase
    settle(%{state | receipt: {:recognized, words}, phase: phase})
  end

  def recognized(_, _, _), do: :ignored

  @spec receipt(t(), reference(), atom(), String.t(), non_neg_integer()) :: result()
  def receipt(%{reply: reply, receipt: nil} = state, reply, status, prefix, end_ms)
      when is_reference(reply) and is_integer(end_ms) and end_ms >= 0 do
    if terminal?(state.finished?, status) and is_binary(prefix) and
         String.starts_with?(state.text, prefix) and String.valid?(prefix) do
      settle(%{state | phase: :closed, receipt: {prefix, end_ms}})
    else
      {:error, :invalid_receipt}
    end
  end

  def receipt(_, _, _, _, _), do: :ignored

  defp terminal?(true, :completed), do: true
  defp terminal?(_, status), do: status in [:interrupted, :cancelled, :failed]

  @spec played(t(), reference(), non_neg_integer()) :: result()
  def played(%{reply: reply, played: nil} = state, reply, ms)
      when is_reference(reply) and is_integer(ms) and ms >= 0,
      do: settle(%{state | played: ms, phase: :closed})

  def played(_, _, _), do: :ignored

  @doc false
  def heard(ms, words) when is_integer(ms) and ms > 0, do: words
  def heard(_, _), do: nil

  defp settle(%{receipt: {:recognized, words}, played: ms} = state) when is_integer(ms),
    do: complete(state, heard(ms, words))

  defp settle(%{receipt: {prefix, end_ms}, played: ms} = state) when is_integer(ms) do
    heard = if end_ms > 0 and ms >= end_ms and prefix != "", do: prefix
    complete(state, heard)
  end

  defp settle(state), do: {:ok, state, :waiting}

  defp complete(state, words) do
    next = %{new(state.generation) | turns: state.turns}
    {:ok, next, {:settle, state.reply, words}}
  end
end
