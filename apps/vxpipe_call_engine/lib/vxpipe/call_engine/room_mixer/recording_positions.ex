defmodule Vxpipe.CallEngine.RoomMixer.RecordingPositions do
  @moduledoc false

  alias Vxpipe.CallEngine.Recording.EgressHandoff

  # One inference cursor per live credential. Only recently active source
  # runs and bounded fingerprints survive a flush. No PCM is retained here.
  defstruct cursors: %{}, written: %{}, fingerprints: %{}

  # A single output cannot overlap itself. Use the actual start for a
  # different cue and retain the handoff's packet cadence within a run.
  def assign(positions, handoff, frame, size) do
    cursor = Map.get(positions.cursors, EgressHandoff.id(handoff))
    previous_end = if cursor, do: cursor.start + size, else: 0
    start = max(frame.timestamp, previous_end)
    frame = %{frame | timestamp: start}

    case frame.recording_position do
      nil -> %{frame | recording_position: infer(cursor, frame, size)}
      {run, _} -> start_cue(cursor, frame, run, size)
    end
  end

  defp start_cue(%{position: {run, _}}, frame, run, _), do: frame

  defp start_cue(_, frame, _, size) do
    {_, finish} = frame.recording_window
    %{frame | timestamp: max(frame.timestamp, finish - size)}
  end

  defp infer(%{position: {{:inferred, _} = run, index}} = cursor, frame, size) do
    {sent, _} = frame.recording_window

    if cursor.scope == scope(frame) and
         continuous?(frame.sequence_number, cursor.sequence, sent, cursor.sent, size),
       do: {run, index + 1},
       else: fresh()
  end

  defp infer(_, _, _), do: fresh()

  def continuous?(sequence, previous, sent, last_sent, size) do
    sequence == previous + 1 and sent >= last_sent and sent - last_sent < 2 * size
  end

  # Legacy frames have no source ID. Count them together only after observing
  # the same PCM on overlapping listeners. Divergence ends that inference.
  def remember(positions, handoff, frame, matching) do
    id = EgressHandoff.id(handoff)

    {sent, _} = frame.recording_window

    position =
      if inferred?(frame), do: inferred_position(frame, matching), else: frame.recording_position

    cursor = %{
      scope: scope(frame),
      sequence: frame.sequence_number,
      sent: sent,
      start: frame.timestamp,
      position: position
    }

    positions = touch(positions, frame)
    %{positions | cursors: Map.put(positions.cursors, id, cursor)}
  end

  # Expire the whole run on inactivity. A late listener can still be
  # traversing the first range while the writer advances past a gap.
  defp touch(positions, %{recording_position: {run, _}} = frame) when is_reference(run) do
    key = {scope(frame), run}

    case Map.fetch(positions.written, key) do
      {:ok, history} ->
        updated = %{history | at: max(history.at, frame.timestamp)}
        %{positions | written: Map.put(positions.written, key, updated)}

      :error ->
        positions
    end
  end

  defp touch(positions, _), do: positions

  defp inferred_position(frame, nil), do: frame.recording_position

  defp inferred_position(frame, matching) do
    if inferred?(matching) and matching.payload == frame.payload,
      do: matching.recording_position,
      else: fresh()
  end

  defp inferred?(%{recording_position: {{:inferred, _}, _}}), do: true
  defp inferred?(_), do: false
  defp fresh, do: {{:inferred, make_ref()}, 0}

  # A keyed run can outlast the entire mixer queue. Compress contiguous
  # positions only. Missing packets must never be treated as delivered.
  def check(positions, %{recording_position: {run, index}} = frame) when is_reference(run) do
    case Map.get(positions.written, {scope(frame), run}) do
      nil ->
        {:new, frame}

      %{retired: floor} when index <= floor ->
        :retired

      %{spans: [{_, latest, _} | _] = spans} ->
        case Enum.find(spans, fn {first, last, _} -> contains?(first, last, index) end) do
          nil -> {:new, %{frame | recording_backfill?: index < latest}}
          {_, _, selected} -> {:duplicate, selected}
        end
    end
  end

  def check(positions, frame) do
    case Map.fetch(positions.fingerprints, {scope(frame), frame.recording_position}) do
      {:ok, {_, digest, selected}} ->
        if digest == fingerprint(frame),
          do: {:duplicate, selected},
          else: {:new, %{frame | recording_position: fresh()}}

      :error ->
        {:new, frame}
    end
  end

  def contains?(first, last, index), do: first <= index and index <= last

  def flush(positions, buckets, through, config) do
    limit = config.history_frames
    oldest = through - limit * config.frame_samples
    written = Map.reject(positions.written, fn {_, history} -> history.at <= oldest end)
    fingerprints = Map.reject(positions.fingerprints, fn {_, {at, _, _}} -> at <= oldest end)
    retained = %{positions | written: written, fingerprints: fingerprints}

    for {at, bucket} <- buckets, at > oldest, {_, frame} <- bucket, reduce: retained do
      acc -> record(acc, frame, at, limit)
    end
  end

  defp record(positions, %{recording_position: {run, index}} = frame, at, limit)
       when is_reference(run) do
    key = {scope(frame), run}
    history = Map.get(positions.written, key, %{at: at, retired: -1, spans: []})
    span = {index, index, frame.recording_selected_connection_id}

    # Keep descending, disjoint ranges. Filling a hole can join both
    # neighbors. Once the queue budget is exhausted fail closed for older
    # positions instead of counting an unknown gap as a duplicate.
    {kept, retired} =
      [span | history.spans]
      |> Enum.sort()
      |> Enum.reduce([], &merge/2)
      |> Enum.split(limit)

    floor =
      case retired do
        [] -> history.retired
        [{_, last, _} | _] -> max(history.retired, last)
      end

    updated = %{at: max(at, history.at), retired: floor, spans: kept}
    %{positions | written: Map.put(positions.written, key, updated)}
  end

  defp record(positions, frame, at, _) do
    key = {scope(frame), frame.recording_position}
    value = {at, fingerprint(frame), frame.recording_selected_connection_id}
    %{positions | fingerprints: Map.put(positions.fingerprints, key, value)}
  end

  defp merge({first, last, selected}, [{start, stop, prior} | rest]) when first <= stop + 1 do
    # With several winners there is no single accurate connection sample.
    winner = if prior == selected, do: selected
    [{start, max(last, stop), winner} | rest]
  end

  defp merge(span, spans), do: [span | spans]

  def retain(positions, live) do
    %{positions | cursors: Map.take(positions.cursors, Map.keys(live))}
  end

  def install_policy(positions, revision) do
    cursors = Map.filter(positions.cursors, fn {_, %{scope: {rev, _, _}}} -> rev == revision end)
    current? = fn {{{rev, _, _}, _}, _} -> rev == revision end

    %__MODULE__{
      cursors: cursors,
      written: Map.filter(positions.written, current?),
      fingerprints: Map.filter(positions.fingerprints, current?)
    }
  end

  defp fingerprint(frame), do: :crypto.hash(:sha256, frame.payload)
  defp scope(frame), do: {frame.policy_revision, frame.origin, frame.source_participant_id}
end
