defmodule Vxpipe.CallEngine.Speech.PlayedAudio do
  @moduledoc """
  Bounded, unmixed mono PCM for a single authorized output and listener.

  Keep the original playout rate. Only a matching local receipt can select
  the prefix for recognition. Neither queuing nor remote hearing is measured.
  """
  @enforce_keys [:origin, :rate, :deadline]
  @derive {Inspect, only: [:rate]}
  defstruct @enforce_keys ++ [pcm: <<>>]

  @max_bytes 1_048_576
  @max_seconds 30

  def open(origin, rate, deadline)
      when is_map(origin) and rate in 1..48_000 and is_integer(deadline),
      do: %__MODULE__{origin: origin, rate: rate, deadline: deadline}

  def open(_, _, _), do: :unavailable

  def append(nil, _, _, _), do: nil

  def append(%__MODULE__{origin: origin} = buffer, origin, frame, now)
      when is_binary(frame) and rem(byte_size(frame), 2) == 0 do
    size = byte_size(buffer.pcm) + byte_size(frame)

    if now < buffer.deadline and fits?(size, buffer.rate),
      do: %{buffer | pcm: buffer.pcm <> frame},
      else: :unavailable
  end

  def append(_, _, _, _), do: :unavailable

  @doc false
  def fits?(size, rate), do: size <= @max_bytes and size <= 2 * rate * @max_seconds

  def delta(%__MODULE__{origin: origin, deadline: deadline} = buffer, origin, ms, offset, now)
      when is_integer(ms) and ms > 0 and now < deadline do
    size = prefix_bytes(byte_size(buffer.pcm), buffer.rate, ms)

    if size >= offset and size > 0,
      do: {:ok, :binary.copy(binary_part(buffer.pcm, offset, size - offset))},
      else: :unavailable
  end

  def delta(_, _, _, _, _), do: :unavailable

  def played(nil, _, _, _), do: nil

  def played(%__MODULE__{origin: origin, deadline: deadline} = buffer, origin, {:ok, ms}, now)
      when is_integer(ms) and ms >= 0 and now < deadline do
    case prefix_bytes(byte_size(buffer.pcm), buffer.rate, ms) do
      0 when ms == 0 -> :silent
      0 -> :unavailable
      size -> {:ok, :binary.copy(binary_part(buffer.pcm, 0, size))}
    end
  end

  def played(_, _, _, _), do: :unavailable

  @doc false
  def prefix_bytes(size, rate, ms), do: min(size, div(rate * ms, 1_000) * 2)
end
