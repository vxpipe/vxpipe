defmodule Vxpipe.CallEngine.Speech.ClipTranscript do
  @moduledoc "Ordered final segments for one finite input, bounded including separators."
  @derive {Inspect, only: [:bytes]}
  defstruct finals: %{}, reversed: [], bytes: 0

  def append(state, ref, text) do
    case Map.fetch(state.finals, ref) do
      {:ok, ^text} -> {:ok, state}
      {:ok, _conflict} -> {:error, :conflicting_segment}
      :error -> add(state, ref, text)
    end
  end

  defp add(state, ref, text) do
    separator = if state.reversed == [], do: 0, else: 1
    bytes = state.bytes + separator + byte_size(text)

    cond do
      not fits?(map_size(state.finals), bytes) ->
        {:error, :transcript_overflow}

      String.trim(text) == "" ->
        {:error, :empty_segment}

      true ->
        text = :binary.copy(text)

        {:ok,
         %__MODULE__{
           finals: Map.put(state.finals, ref, text),
           reversed: [text | state.reversed],
           bytes: bytes
         }}
    end
  end

  @doc false
  def fits?(prior, bytes), do: prior < 64 and bytes <= 65_536

  def finish(%__MODULE__{reversed: []}), do: {:error, :no_transcript}
  def finish(%__MODULE__{reversed: parts}), do: {:ok, Enum.join(Enum.reverse(parts), " ")}
end
