defmodule Vxpipe.CallEngine.Capability.SpeechToSpeech.OutputTranscript do
  @moduledoc false

  alias Vxpipe.CallEngine.Capability.SpeechToSpeech.Output
  alias Vxpipe.CallEngine.Capability.SpeechToSpeech.Opening
  alias Vxpipe.CallEngine.Speech.PlaybackText

  @default_timeout_ms 5_000
  @maximum_timeout_ms 30_000
  @maximum_fragments 256
  @maximum_fragment_bytes 65_536

  def timeout_ms(options) do
    case Keyword.get(options, :output_transcript_timeout_ms, @default_timeout_ms) do
      timeout when is_integer(timeout) and timeout > 0 and timeout <= @maximum_timeout_ms ->
        {:ok, timeout}

      _invalid ->
        {:error, :invalid_output_transcript_timeout}
    end
  end

  def accept(event, %{active_output: %{provider_turn: turn, text_final?: false} = output} = state)
      when turn == event.turn_ref do
    if expired?(output),
      do: Output.stop_unavailable(:output_transcript_timeout, state),
      else: accept_current(event, output, state)
  end

  def accept(_event, state), do: {:noreply, state}

  defp accept_current(event, output, state) do
    final? = state.descriptor.output_settlement == :transcript_end and event.final == true

    with {:ok, output} <- add_text(output, event) do
      output = %{output | text_final?: final?}

      output =
        if final? and output.text_deadline != nil do
          Process.cancel_timer(output.text_deadline)
          %{output | text_deadline: nil}
        else
          output
        end

      Output.maybe_finish_turn(%{state | active_output: output})
    else
      :ignore -> {:noreply, state}
      {:error, :output_text_overflow} -> Output.stop_unavailable(:output_text_overflow, state)
    end
  end

  defp add_text(%{output: %{ref: ref}} = output, %{output_ref: ref} = event) do
    bytes = output.fragment_bytes + byte_size(event.text)

    if length(output.fragments) >= @maximum_fragments or bytes > @maximum_fragment_bytes do
      {:error, :output_text_overflow}
    else
      fragment = {event.audio_start_ms, event.audio_end_ms, event.text}
      {:ok, %{output | fragments: [fragment | output.fragments], fragment_bytes: bytes}}
    end
  end

  defp add_text(output, %{output_ref: nil, text: text, word_spans: spans}),
    do: {:ok, Map.merge(output, %{pending_text: text, word_spans: spans})}

  defp add_text(_output, _foreign_output), do: :ignore

  # The first estimated fragment timestamp includes the retained lead. Only after the
  # entire output played can we accept an approximate end shifted beyond the
  # PCM by that lead. Interruptions and provider receipts stay on the strict clock.
  def completed_text(
        %{fragments: [_ | _] = fragments, input_samples: samples},
        played_ms,
        %{output_timing: :fragment, format: format}
      )
      when is_integer(played_ms) and samples > 0 and
             played_ms * format.sample_rate * format.channels >= samples * 1_000 do
    [{lead_ms, _, _} | _] = ordered = Enum.reverse(fragments)
    played_fragments(ordered, played_ms, lead_ms)
  end

  def completed_text(output, played_ms, _descriptor), do: text(output, played_ms)

  def text(%{fragments: [_ | _]} = output, played_ms),
    do: played_fragments(Enum.reverse(output.fragments), played_ms, 0)

  def text(%{pending_text: ""}, _played_ms), do: nil
  def text(%{pending_text: text}, _played_ms), do: text

  defp played_fragments(fragments, played_ms, lead_ms) do
    fragments
    |> Enum.take_while(fn {start_ms, end_ms, _text} ->
      end_ms <= played_ms or (start_ms < played_ms and end_ms - lead_ms <= played_ms)
    end)
    |> Enum.map_join("", fn {_start_ms, _end_ms, text} -> text end)
    |> case do
      "" -> nil
      text -> text
    end
  end

  def prefix(_, ms, _) when not is_integer(ms) or ms <= 0, do: nil

  def prefix(%{word_spans: [_ | _] = spans, pending_text: text}, ms, :optional_word) do
    timing = PlaybackText.add(nil, {:word, spans})

    case PlaybackText.cut(timing, text, ms) do
      {:cut, text, _} when text != "" -> text
      _ -> nil
    end
  end

  def prefix(%{fragments: [_ | _] = reversed}, ms, :fragment) do
    fragments = Enum.reverse(reversed)
    all = Enum.map_join(fragments, "", &elem(&1, 2))

    {before, remaining} =
      Enum.split_while(fragments, fn {start, stop, _} -> start < ms and stop <= ms end)

    played = Enum.map_join(before, "", &elem(&1, 2))

    head =
      case remaining do
        [{start, _, part} | _] when start < ms ->
          played <> PlaybackText.started_word(part)

        _ ->
          played
      end

    rounded_fragment(head, all)
  end

  def prefix(%{fragments: [_ | _]} = output, ms, timing) when timing in [:receipt, :local_word],
    do: text(output, ms)

  # A local burst association or untimed final cannot prove a partial word was played.
  def prefix(_, _, _), do: nil

  defp rounded_fragment("", _), do: nil

  defp rounded_fragment(head, all) do
    tail = binary_part(all, byte_size(head), byte_size(all) - byte_size(head))

    case PlaybackText.round_word(head, tail) do
      "" -> nil
      text -> text
    end
  end

  # This model was admitted with an independent binding for played audio.
  # Native transcript deadlines must never delay release of its audio slot.
  def acknowledge_generation(%{agent_transcription: binding} = state) when not is_nil(binding),
    do: %{state | active_output: %{state.active_output | generation_done?: true}}

  def acknowledge_generation(state) do
    output = %{state.active_output | generation_done?: true}

    output =
      cond do
        state.descriptor.output_settlement == :generation_boundary ->
          %{output | text_final?: is_binary(output.pending_text) or output.fragments != []}

        output.text_final? or output.text_deadline != nil ->
          output

        true ->
          expires = System.monotonic_time(:millisecond) + state.output_transcript_timeout_ms

          timer =
            Process.send_after(
              self(),
              {:vxpipe_output_transcript_timeout, output.output.ref},
              state.output_transcript_timeout_ms
            )

          %{output | text_deadline: timer, text_expires_at: expires}
      end

    state = %{state | active_output: output}

    if Opening.audio_only?(state),
      do: %{state | active_output: %{output | text_final?: true}},
      else: state
  end

  def generated(%{agent_transcription: binding} = state) when not is_nil(binding),
    do: Output.maybe_finish_turn(state)

  def generated(%{active_output: output} = state) do
    cond do
      Opening.audio_only?(state) ->
        Output.maybe_finish_turn(state)

      state.descriptor.output_settlement == :generation_boundary and not ready?(output) ->
        Output.stop_unavailable(:output_transcript_missing, state)

      expired?(output) ->
        Output.stop_unavailable(:output_transcript_timeout, state)

      true ->
        Output.maybe_finish_turn(state)
    end
  end

  def expire(
        ref,
        %{active_output: %{output: %{ref: ref}, generation_done?: true, text_final?: false}} =
          state
      ),
      do: Output.stop_unavailable(:output_transcript_timeout, state)

  def expire(_ref, state), do: {:noreply, state}

  def ready?(output),
    do: output.text_final? and (is_binary(output.pending_text) or output.fragments != [])

  defp expired?(%{text_final?: false, text_expires_at: deadline}) when is_integer(deadline),
    do: System.monotonic_time(:millisecond) >= deadline

  defp expired?(_output), do: false
end
