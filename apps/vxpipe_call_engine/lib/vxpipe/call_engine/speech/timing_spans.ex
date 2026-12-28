defmodule Vxpipe.CallEngine.Speech.TimingSpans do
  @moduledoc "Decode optional provider timing arrays without changing the PCM delivery contract."

  def seconds(basis, tokens, starts, ends), do: arrays(basis, tokens, starts, ends, :seconds)

  def characters(chars, starts, durations),
    do: arrays(:character, chars, starts, durations, :duration)

  defp arrays(basis, [_ | _] = tokens, starts, ends, mode)
       when is_list(starts) and is_list(ends) and length(tokens) <= 65_536 and
              length(tokens) == length(starts) and length(tokens) == length(ends) do
    spans = Enum.zip([tokens, starts, ends])
    if Enum.all?(spans, &valid?/1), do: {basis, Enum.map(spans, &convert(&1, mode))}
  end

  defp arrays(_, _, _, _, _), do: nil

  defp valid?({token, start, stop}),
    do:
      is_binary(token) and token != "" and is_number(start) and is_number(stop) and
        start >= 0 and stop >= 0 and start <= 3_600_000 and stop <= 3_600_000

  defp convert({text, start, duration}, :duration), do: {text, start, start + duration}
  defp convert({text, start, stop}, :seconds), do: {text, round(start * 1000), round(stop * 1000)}

  def words([_ | _] = words, start_key, end_key, origin)
      when is_integer(origin) and origin >= 0 and length(words) <= 65_536 do
    spans =
      Enum.map(words, fn
        %{"word" => word, ^start_key => start, ^end_key => stop}
        when is_integer(start) and is_integer(stop) ->
          {word, start - origin, stop - origin}

        _ ->
          nil
      end)

    if Enum.all?(spans, &valid_word?/1), do: {:word, spans}
  end

  def words(_, _, _, _), do: nil
  defp valid_word?(nil), do: false
  defp valid_word?(span), do: valid?(span)

  def shift({basis, spans}, offset),
    do:
      {basis,
       Enum.map(spans, fn {text, start, stop} -> {text, start + offset, stop + offset} end)}

  def audio(frame, _, nil), do: {:ok, frame}
  def audio(frame, :stream, evidence), do: {:ok, {:timed, frame, evidence}}
  def audio(frame, clock, evidence), do: {:ok, {:timed, frame, {clock, evidence}}}
end
