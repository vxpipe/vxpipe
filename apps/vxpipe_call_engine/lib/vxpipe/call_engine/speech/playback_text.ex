defmodule Vxpipe.CallEngine.Speech.PlaybackText do
  @moduledoc """
  Optional evidence for one utterance. Adapters supply request-relative milliseconds.
  Never estimate a text position from the ratio of played to generated audio.
  """

  @derive {Inspect, only: []}
  defstruct [:receipt, :segment, tracks: %{}]

  @order [:word, :character, :estimated_word]
  # Limit expansion to scripts where a word boundary is visible in the source.
  @scripts ~w(Latin Cyrillic Greek Arabic Hebrew Hangul Devanagari Bengali Gurmukhi
              Gujarati Tamil Telugu Kannada Malayalam)
  # Script properties can also match punctuation such as the Arabic question mark.
  @letter "(?=[\\p{L}\\d])[" <> Enum.map_join(@scripts, "", &("\\p{" <> &1 <> "}")) <> "\\d]"
  @word_start Regex.compile!("^" <> @letter, "u")
  @continuation Regex.compile!("^(?:['’-]?" <> @letter <> "\\p{M}*)*", "u")
  # A fragment onset gives us at most one identifiable word. Allow opening
  # punctuation, contractions and dotted words/numbers in the same scripts
  # we can already complete. Whitespace alone cannot segment every language.
  @numeric_separator "(?<=\\d)[,:/](?=\\d)"
  @caption_word Regex.compile!(
                  "^\\s*[^\\s\\p{L}\\p{N}]*#{@letter}(?:['’.-]?#{@letter}|\\p{M}|#{@numeric_separator})*%?",
                  "u"
                )
  @limit 65_536

  def add(nil, evidence), do: add(%__MODULE__{}, evidence)

  def add(timing, {:receipt, heard, remaining})
      when is_binary(heard) and is_binary(remaining) and
             byte_size(heard) + byte_size(remaining) <= @limit,
      do: %{timing | receipt: {heard, remaining}}

  def add(timing, {:cumulative, id, {:word, _} = update}) do
    # Retain the immutable prefix preceding the replaceable subtitle.
    base =
      case timing.segment do
        {^id, prior} -> prior
        _ -> Map.get(timing.tracks, :word, {[], 0, 0})
      end

    add(%{timing | segment: {id, base}, tracks: Map.put(timing.tracks, :word, base)}, update)
  end

  def add(timing, {basis, spans}) when basis in @order and is_list(spans) do
    track = Map.get(timing.tracks, basis, {[], 0, 0})
    updated = Enum.reduce_while(spans, track, &append/2)
    %{timing | tracks: Map.put(timing.tracks, basis, updated)}
  end

  def add(timing, _optional), do: timing

  defp append({text, start, stop} = span, {rev, bytes, previous})
       when is_binary(text) and byte_size(text) > 0 and byte_size(text) + bytes <= @limit and
              is_number(start) and is_number(stop) and start >= previous and stop >= start and
              stop <= 3_600_000 do
    {:cont, {[span | rev], bytes + byte_size(text), start}}
  end

  defp append(_, _), do: {:halt, :invalid}

  def cut(%__MODULE__{} = timing, text, ms) when is_integer(ms) and ms >= 0 do
    with :no_cut <- receipt(timing.receipt, text, ms) do
      Enum.find_value(@order, :no_cut, fn basis ->
        case Map.get(timing.tracks, basis) do
          {[_ | _] = rev, _, _} -> prefix(Enum.reverse(rev), text, ms, basis, timing.segment)
          _ -> nil
        end
      end)
    end
  end

  def cut(_, _, _), do: :no_cut

  defp receipt({heard, rest}, text, ms) when ms > 0 or heard == "" do
    if heard <> rest == text or
         String.trim_trailing(heard) <> " " <> String.trim_leading(rest) == text,
       do: {:cut, String.trim_trailing(heard), :receipt},
       else: :no_cut
  end

  defp receipt(_, _, _), do: :no_cut

  defp prefix(spans, text, ms, :character, _segment) do
    spans = spans |> Enum.reverse() |> Enum.drop_while(&whitespace?/1) |> Enum.reverse()

    if spans != [] do
      match_prefix(spans, text, ms, :character) || match_unpadded(spans, text, ms)
    end
  end

  defp prefix(spans, text, ms, basis, segment), do: match_prefix(spans, text, ms, basis, segment)

  defp match_unpadded(spans, text, ms) do
    case Enum.drop_while(spans, &whitespace?/1) do
      [] -> nil
      trimmed -> match_prefix(trimmed, text, ms, :character)
    end
  end

  @doc false
  def started?(start, playback), do: playback >= 0 and start < playback

  defp whitespace?({token, _, _}), do: String.trim(token) == ""

  defp match_prefix(spans, text, ms, basis, segment \\ nil) do
    case Enum.reduce_while(spans, {text, 0}, &match_span(&1, &2, ms, basis)) do
      :invalid ->
        nil

      {_, bytes} ->
        bytes = if basis == :word and segment != nil, do: word_end(text, bytes), else: bytes
        <<head::binary-size(^bytes), tail::binary>> = text
        {:cut, finish(head, tail, basis), basis}
    end
  end

  # Cumulative subtitles can split one word across several timed tokens.
  # Expand only after every token matches. Keep any already timed separator
  # so finish/3 can attach closing punctuation at the original position.
  defp word_end(text, bytes) do
    # A connector can have its own timestamp. Include it in the continuation
    # check so "don’t" cannot shrink to "don’" as playback advances.
    position =
      case String.last(binary_part(text, 0, bytes)) do
        mark when mark in ["'", "’", "-"] -> bytes - byte_size(mark)
        _ -> bytes
      end

    <<head::binary-size(^position), tail::binary>> = text
    max(bytes, byte_size(round_word(head, tail)))
  end

  defp match_span({token, start, _}, {rest, bytes}, ms, basis) do
    source = if basis == :character, do: rest, else: skip_separators(rest, token)
    size = byte_size(token)

    case source do
      <<^token::binary-size(^size), tail::binary>> ->
        matched =
          if started?(start, ms), do: bytes + byte_size(rest) - byte_size(tail), else: bytes

        {:cont, {tail, matched}}

      _ ->
        {:halt, :invalid}
    end
  end

  defp skip_separators(rest, token) do
    if String.starts_with?(rest, token), do: rest, else: Regex.replace(~r/^[\s\p{P}]+/u, rest, "")
  end

  defp finish("", _, _), do: ""

  defp finish(head, tail, :character), do: round_word(head, tail)

  defp finish(head, tail, _) do
    [punctuation] = Regex.run(~r/^[\p{Pe}\p{Pf}.,!?…。、！？]*/u, tail)
    String.trim_trailing(head <> punctuation)
  end

  @doc "The defensible first word of a started, approximately timed caption."
  def started_word(caption) do
    case Regex.run(@caption_word, caption) do
      [word] ->
        tail = binary_part(caption, byte_size(word), byte_size(caption) - byte_size(word))
        finish(word, tail, :word)

      nil ->
        ""
    end
  end

  @word_tail Regex.compile!("^['’-]?#{@letter}", "u")
  @word_cluster Regex.compile!("^(?:#{@letter}|\\p{M}|['’-])", "u")

  @doc "Keep only whole words when a hard request boundary falls inside a spaced word."
  def confirmed_prefix(prefix, rest) do
    # Count whole graphemes back from the split. Reversing a grapheme keeps
    # joiners in their original order, so a regex byte offset is unsafe here.
    if Regex.match?(@word_tail, rest) do
      size =
        prefix
        |> String.graphemes()
        |> Enum.reverse()
        |> Enum.reduce_while(byte_size(prefix), fn cluster, bytes ->
          if Regex.match?(@word_cluster, cluster),
            do: {:cont, bytes - byte_size(cluster)},
            else: {:halt, bytes}
        end)

      String.trim_trailing(binary_part(prefix, 0, size))
    else
      String.trim_trailing(prefix)
    end
  end

  @doc "Complete the final started grapheme and, for spaced scripts, the rest of its word."
  def round_word("", _), do: ""

  def round_word(head, tail) do
    {grapheme, rest} = String.next_grapheme(String.last(head) <> tail)
    complete = head <> binary_part(tail, 0, byte_size(tail) - byte_size(rest))

    if Regex.match?(@word_start, grapheme) do
      [ending] = Regex.run(@continuation, rest)
      complete <> ending
    else
      String.trim_trailing(complete)
    end
  end
end
