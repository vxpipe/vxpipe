defmodule Vxpipe.CallEngine.Speech.Duplex.OutputSegmenter do
  @moduledoc """
  Segments a GPT-Live-style continuous output stream into admitted output turns.

  The provider streams output audio with no turn, timing or completion events.
  An energy gate over the output PCM marks burst boundaries; it never changes the
  audio it forwards. A pre-roll of recent sub-threshold audio is replayed at the
  start of each burst so quiet word onsets are not clipped, and pauses shorter
  than the gap stay inside the burst. Silence between bursts is not forwarded.

  The module is pure and clock-free: all durations are audio time. The adapter
  maps `{:open, ref}`/`{:audio, ref, pcm}`/`{:close, ref}` onto
  `Session.admit_output/2`, the credited PCM path and `:output_completed`.

  Transcript fragments are aligned to bursts with `fragment/2`. The first
  aligned fragment sets the provider time of the speech onset. Playback also
  includes the quiet frames retained before that onset. A delayed fragment in
  an earlier speech interval stays with that output. A fragment with no
  matching audio after `fragment_timeout_ms` of further output is dropped and
  counted, never published as spoken text.
  """

  @default_sample_rate 24_000
  @default_frame_ms 20
  @default_gap_ms 800
  @default_pre_roll_ms 300
  @default_buffer_ms 2_000
  @default_fragment_timeout_ms 3_000
  @default_silence_floor 0
  @default_activation_offset 1_000
  @default_deactivation_offset 300
  @maximum_retired_outputs 8
  @maximum_sample 32_768

  @enforce_keys [:config]
  defstruct [
    :config,
    :phase,
    :pending,
    :pre_roll,
    :silence_frames,
    :output_ref,
    :output_order,
    :outputs,
    :burst_ms,
    :buffer,
    :produced_ms,
    :held,
    :dropped,
    provider_ms: 0,
    previous_end_ms: 0,
    closed_bursts: 0,
    burst_text: "",
    pre_roll_ms: 0
  ]

  @type t :: %__MODULE__{}

  @spec new(keyword()) :: {:ok, t()} | {:error, :invalid_configuration}
  def new(options \\ [])

  def new(options) when is_list(options) do
    with true <- Keyword.keyword?(options),
         true <- length(Keyword.keys(options)) == length(Enum.uniq(Keyword.keys(options))),
         true <- Enum.all?(Keyword.keys(options), &(&1 in allowed_options())),
         {:ok, config} <- config(options) do
      {:ok, initial_state(config)}
    else
      _invalid -> {:error, :invalid_configuration}
    end
  end

  def new(_options), do: {:error, :invalid_configuration}

  @doc "Push provider output PCM; returns forwarded events or an explicit overflow."
  @spec push_pcm(t(), binary(), :provider | :idle) ::
          {t(), [term()]} | {:error, :buffer_overflow, t()}
  def push_pcm(%__MODULE__{} = state, pcm, source \\ :provider) when is_binary(pcm) do
    state = %{state | pending: state.pending <> pcm}
    {frames, pending} = split_frames(state.pending, state.config.frame_bytes)
    state = %{state | pending: pending}

    # A local idle timer can complete the closing gap without receiving
    # another provider sample. It cannot advance the provider clock.
    step_ms = if source == :idle, do: 0, else: state.config.frame_ms

    case process_frames(state, frames, step_ms) do
      {:error, :buffer_overflow, state} ->
        {:error, :buffer_overflow, state}

      {state, events} ->
        {state, results} = check_held(state)
        {state, events ++ results}
    end
  end

  @doc "Confirm output admission and flush any buffered burst audio."
  @spec admitted(t(), reference()) :: {t(), [term()]}
  def admitted(%__MODULE__{phase: :awaiting, output_ref: ref} = state, ref),
    do: {%{state | phase: :open, buffer: <<>>}, [{:audio, ref, state.buffer}]}

  def admitted(%__MODULE__{} = state, ref) when is_reference(ref) do
    case Map.get(state.outputs, ref) do
      %{pending_pcm: pcm} ->
        outputs = Map.update!(state.outputs, ref, &Map.delete(&1, :pending_pcm))
        {%{state | outputs: outputs}, [{:audio, ref, pcm}]}

      _other ->
        {state, []}
    end
  end

  def admitted(%__MODULE__{} = state, _ref), do: {state, []}

  @doc "Align one provider output transcript fragment to an admitted output."
  @spec fragment(t(), map()) :: {t(), [term()]}
  # With no provider timings we can attribute text only to the whole burst.
  def fragment(%__MODULE__{} = state, %{text: text, timing: :burst} = fragment) do
    separator =
      if state.burst_text == "" or Map.get(fragment, :continuation?, false), do: "", else: " "

    cond do
      state.phase == :closed ->
        {state, [{:dropped, text}]}

      byte_size(state.burst_text) + byte_size(text) + byte_size(separator) > 65_536 ->
        {state, [{:dropped, text}]}

      true ->
        {%{state | burst_text: state.burst_text <> separator <> text}, []}
    end
  end

  def fragment(%__MODULE__{} = state, fragment) do
    case normalize_fragment(fragment) do
      {:ok, text, start_ms, end_ms} ->
        case align(state, text, start_ms, end_ms) do
          {:ok, state, result} ->
            {state, [result]}

          :pending ->
            held = [
              %{text: text, start_ms: start_ms, end_ms: end_ms, held_at: state.produced_ms}
              | state.held
            ]

            check_held(%{state | held: held})
        end

      :error ->
        {state, []}
    end
  end

  @doc "Close an open burst and drop any unmatchable fragments."
  @spec finish(t()) :: {t(), [term()]}
  def finish(%__MODULE__{} = state) do
    {state, events} =
      case state.phase do
        :closed -> {state, []}
        _open -> close_burst(state)
      end

    dropped = Enum.map(state.held, &{:dropped, &1.text})
    {%{state | held: [], dropped: state.dropped + length(state.held)}, events ++ dropped}
  end

  @spec burst?(t()) :: boolean()
  def burst?(%__MODULE__{phase: :closed}), do: false
  def burst?(%__MODULE__{}), do: true

  @spec dropped(t()) :: non_neg_integer()
  def dropped(%__MODULE__{dropped: dropped}), do: dropped

  defp initial_state(config) do
    %__MODULE__{
      config: config,
      phase: :closed,
      pending: <<>>,
      pre_roll: [],
      silence_frames: 0,
      output_ref: nil,
      output_order: [],
      outputs: %{},
      burst_ms: 0,
      buffer: <<>>,
      produced_ms: 0,
      held: [],
      dropped: 0
    }
  end

  defp allowed_options do
    [
      :sample_rate,
      :frame_ms,
      :gap_ms,
      :pre_roll_ms,
      :buffer_ms,
      :fragment_timeout_ms,
      :silence_floor,
      :activation_threshold,
      :deactivation_threshold
    ]
  end

  defp config(options) do
    sample_rate = Keyword.get(options, :sample_rate, @default_sample_rate)
    frame_ms = Keyword.get(options, :frame_ms, @default_frame_ms)
    gap_ms = Keyword.get(options, :gap_ms, @default_gap_ms)
    pre_roll_ms = Keyword.get(options, :pre_roll_ms, @default_pre_roll_ms)
    buffer_ms = Keyword.get(options, :buffer_ms, @default_buffer_ms)
    fragment_timeout_ms = Keyword.get(options, :fragment_timeout_ms, @default_fragment_timeout_ms)
    silence_floor = Keyword.get(options, :silence_floor, @default_silence_floor)

    activation =
      Keyword.get(options, :activation_threshold, silence_floor + @default_activation_offset)

    deactivation =
      Keyword.get(options, :deactivation_threshold, silence_floor + @default_deactivation_offset)

    with true <- is_integer(sample_rate) and sample_rate > 0,
         true <- is_integer(frame_ms) and frame_ms > 0,
         true <- is_integer(gap_ms) and gap_ms > 0,
         true <- is_integer(pre_roll_ms) and pre_roll_ms >= 0,
         true <- is_integer(buffer_ms) and buffer_ms > 0,
         true <- is_integer(fragment_timeout_ms) and fragment_timeout_ms > 0,
         true <- is_integer(silence_floor) and silence_floor in 0..@maximum_sample,
         true <- is_integer(activation) and activation > deactivation,
         true <- is_integer(deactivation) and deactivation >= silence_floor,
         true <- activation <= @maximum_sample + 1,
         frame_bytes = div(sample_rate * frame_ms, 1_000) * 2,
         true <- frame_bytes > 0 do
      {:ok,
       %{
         sample_rate: sample_rate,
         frame_ms: frame_ms,
         frame_bytes: frame_bytes,
         gap_ms: gap_ms,
         pre_roll_frames: div(pre_roll_ms, frame_ms),
         buffer_bytes: div(buffer_ms * sample_rate, 1_000) * 2,
         fragment_timeout_ms: fragment_timeout_ms,
         silence_floor: silence_floor,
         activation_threshold: activation,
         deactivation_threshold: deactivation
       }}
    else
      _invalid -> {:error, :invalid_configuration}
    end
  end

  defp split_frames(pending, frame_bytes) when byte_size(pending) < frame_bytes, do: {[], pending}

  defp split_frames(pending, frame_bytes) do
    <<frame::binary-size(^frame_bytes), rest::binary>> = pending
    {frames, rest} = split_frames(rest, frame_bytes)
    {[frame | frames], rest}
  end

  defp process_frames(state, [], _step_ms), do: {state, []}

  defp process_frames(state, [frame | rest], step_ms) do
    state = %{state | provider_ms: state.provider_ms + step_ms}

    case apply_frame(state, frame) do
      {:error, :buffer_overflow, state} ->
        {:error, :buffer_overflow, state}

      {state, events} ->
        case process_frames(state, rest, step_ms) do
          {:error, :buffer_overflow, state} -> {:error, :buffer_overflow, state}
          {state, more} -> {state, events ++ more}
        end
    end
  end

  defp apply_frame(%{phase: :closed} = state, frame) do
    if active?(state, frame) do
      open_burst(state, frame)
    else
      {%{state | pre_roll: retain(state.pre_roll, frame, state.config.pre_roll_frames)}, []}
    end
  end

  defp apply_frame(%{phase: :awaiting} = state, frame) do
    state = %{
      state
      | buffer: state.buffer <> frame,
        burst_ms: state.burst_ms + state.config.frame_ms,
        produced_ms: state.produced_ms + state.config.frame_ms
    }

    if byte_size(state.buffer) > state.config.buffer_bytes do
      {:error, :buffer_overflow, state}
    else
      state = count_silence(state, frame)

      if silence_gap_reached?(state) do
        close_burst(state)
      else
        {state, []}
      end
    end
  end

  defp apply_frame(%{phase: :open} = state, frame) do
    ref = state.output_ref
    state = %{state | burst_ms: state.burst_ms + state.config.frame_ms}
    state = %{state | produced_ms: state.produced_ms + state.config.frame_ms}
    state = count_silence(state, frame)

    if silence_gap_reached?(state) do
      {state, closed} = close_burst(state)
      {state, [{:audio, ref, frame} | closed]}
    else
      {state, [{:audio, ref, frame}]}
    end
  end

  defp open_burst(state, frame) do
    ref = make_ref()
    pre_roll = IO.iodata_to_binary(Enum.reverse(state.pre_roll))

    # Pre-roll is newest first. Only the quiet onset contiguous with the
    # activation frame belongs to the word. Forward all the PCM either way.
    lead = Enum.drop_while(state.pre_roll, &(not silent?(state, &1)))
    lead_ms = length(lead) * state.config.frame_ms
    pre_roll_ms = length(state.pre_roll) * state.config.frame_ms
    onset_ms = state.provider_ms - state.config.frame_ms - (pre_roll_ms - lead_ms)
    output = %{base_ms: nil, lead_ms: lead_ms, onset_ms: onset_ms}
    order = Enum.take([ref | state.output_order], @maximum_retired_outputs)
    outputs = state.outputs |> Map.take(order) |> Map.put(ref, output)

    state = %{
      state
      | phase: :awaiting,
        output_ref: ref,
        output_order: order,
        outputs: outputs,
        pre_roll: [],
        burst_ms: state.config.frame_ms,
        pre_roll_ms: pre_roll_ms,
        buffer: pre_roll <> frame,
        produced_ms: state.produced_ms + state.config.frame_ms,
        silence_frames: silence_frames(state, frame)
    }

    if byte_size(state.buffer) > state.config.buffer_bytes do
      {:error, :buffer_overflow, state}
    else
      {state, [{:open, ref}]}
    end
  end

  defp close_burst(%{phase: :closed} = state), do: {state, []}

  defp close_burst(state) do
    ref = state.output_ref
    {state, fragments} = check_held(state)
    duration_ms = state.pre_roll_ms + state.burst_ms

    fragments =
      if state.burst_text == "",
        do: fragments,
        else: fragments ++ [{:transcript, ref, state.burst_text, 0, duration_ms}]

    output = Map.fetch!(state.outputs, ref)
    speech_end_ms = duration_ms - state.silence_frames * state.config.frame_ms
    output = Map.merge(output, %{duration_ms: duration_ms, speech_end_ms: speech_end_ms})

    output =
      if state.phase == :awaiting, do: Map.put(output, :pending_pcm, state.buffer), else: output

    # Project only provider PCM onto the caption clock. Without a caption
    # origin, elapsed provider audio alone gives a conservative lower bound.
    previous_end_ms =
      if is_nil(output.base_ms),
        do: state.provider_ms,
        else: output.base_ms + (state.provider_ms - output.onset_ms)

    state = %{
      state
      | phase: :closed,
        previous_end_ms: previous_end_ms,
        output_ref: nil,
        burst_text: "",
        closed_bursts: state.closed_bursts + 1,
        burst_ms: 0,
        buffer: <<>>,
        silence_frames: 0,
        outputs: Map.put(state.outputs, ref, output)
    }

    {state, fragments ++ [{:close, ref}]}
  end

  defp count_silence(state, frame) do
    if silent?(state, frame),
      do: %{state | silence_frames: state.silence_frames + 1},
      else: %{state | silence_frames: 0}
  end

  defp silence_frames(state, frame), do: if(silent?(state, frame), do: 1, else: 0)

  defp silence_gap_reached?(state),
    do: state.silence_frames * state.config.frame_ms >= state.config.gap_ms

  defp align(state, text, start_ms, end_ms) do
    current = Map.get(state.outputs, state.output_ref)

    case find_output(state, text, start_ms) do
      {ref, output} ->
        aligned(state, ref, output, text, start_ms, end_ms)

      :unmatched when start_ms < state.previous_end_ms and end_ms <= state.previous_end_ms ->
        {:ok, %{state | dropped: state.dropped + 1}, {:dropped, text}}

      :unmatched when is_map(current) and is_nil(current.base_ms) ->
        output = %{current | base_ms: start_ms}
        state = %{state | outputs: Map.put(state.outputs, state.output_ref, output)}
        aligned(state, state.output_ref, output, text, start_ms, end_ms)

      _waiting ->
        :pending
    end
  end

  defp aligned(state, ref, output, text, start_ms, end_ms) do
    first = playback_ms(start_ms, output.base_ms, output.lead_ms)
    last = playback_ms(end_ms, output.base_ms, output.lead_ms)
    {:ok, state, {:transcript, ref, text, first, last}}
  end

  # The most recent origin at or before this caption owns the interval.
  # An early delta must wait for that output's PCM, never fall back to an
  # older output whose closing gap happens to cover the same timestamp.
  defp find_output(state, text, start_ms) do
    Enum.find_value(state.output_order, :unmatched, fn ref ->
      output = Map.fetch!(state.outputs, ref)

      if is_integer(output.base_ms) and output.base_ms <= start_ms do
        limit = matching_end(state, ref, output, text)

        cond do
          covers?(start_ms, output.base_ms, output.lead_ms, limit) -> {ref, output}
          ref == state.output_ref -> :pending
          true -> :unmatched
        end
      end
    end)
  end

  # Only trailing punctuation can belong to a closed burst's silent tail.
  defp matching_end(%{output_ref: ref} = state, ref, _, _), do: state.pre_roll_ms + state.burst_ms

  defp matching_end(_, _, output, text) do
    if Regex.match?(~r/^[\p{P}\s]+$/u, text), do: output.duration_ms, else: output.speech_end_ms
  end

  @doc false
  def playback_ms(session_ms, base_ms, lead_ms), do: session_ms - base_ms + lead_ms

  @doc false
  def covers?(start_ms, base_ms, lead_ms, limit_ms),
    do: start_ms >= base_ms and playback_ms(start_ms, base_ms, lead_ms) < limit_ms

  defp check_held(state) do
    {state, results} =
      state.held
      |> Enum.reverse()
      |> Enum.reduce({%{state | held: []}, []}, fn held, {state, results} ->
        case align(state, held.text, held.start_ms, held.end_ms) do
          {:ok, state, result} ->
            {state, [result | results]}

          :pending ->
            if state.produced_ms - held.held_at >= state.config.fragment_timeout_ms do
              {%{state | dropped: state.dropped + 1}, [{:dropped, held.text} | results]}
            else
              {%{state | held: [held | state.held]}, results}
            end
        end
      end)

    {state, Enum.reverse(results)}
  end

  defp active?(state, frame), do: energy(frame) > state.config.activation_threshold
  defp silent?(state, frame), do: energy(frame) <= state.config.deactivation_threshold

  defp energy(frame) do
    for <<sample::signed-little-16 <- frame>>, reduce: 0 do
      acc -> max(acc, abs(sample))
    end
  end

  defp retain(_pre_roll, _frame, 0), do: []
  defp retain(pre_roll, frame, limit), do: Enum.take([frame | pre_roll], limit)

  defp normalize_fragment(%{text: text, start_ms: start_ms, end_ms: end_ms})
       when is_binary(text) and is_integer(start_ms) and is_integer(end_ms) and start_ms >= 0 and
              end_ms >= start_ms,
       do: {:ok, text, start_ms, end_ms}

  defp normalize_fragment(_fragment), do: :error
end
