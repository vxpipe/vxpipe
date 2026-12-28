defmodule Vxpipe.CallEngine.RoomMixer.RecordingSelection do
  @moduledoc false

  alias Vxpipe.CallEngine.Media.NormalizedFrame

  @agent_track "agent-egress"

  @spec stable_agent_mode(String.t()) ::
          {:individual_track, String.t(), String.t(), String.t()}
  def stable_agent_mode(source_id) when is_binary(source_id) do
    {:individual_track, source_id, source_id, @agent_track}
  end

  @spec group_key(NormalizedFrame.t()) ::
          :room | {:source, String.t()} | {:connection, String.t(), String.t(), String.t()}
  def group_key(%NormalizedFrame{} = frame) do
    case Map.get(frame, :origin, :participant) do
      :room ->
        :room

      _participant ->
        if frame.track_id == @agent_track do
          {:source, frame.source_participant_id}
        else
          {:connection, frame.source_participant_id, frame.connection_id, frame.track_id}
        end
    end
  end

  # Copies on different listeners can start anywhere within one frame.
  # Adjacent frames on a single output meet at the endpoint without overlap.
  @spec overlap?(integer(), integer(), pos_integer()) :: boolean()
  def overlap?(a, b, size), do: abs(a - b) < size

  @spec same_group?(NormalizedFrame.t(), NormalizedFrame.t(), pos_integer()) :: boolean()
  def same_group?(%NormalizedFrame{} = a, %NormalizedFrame{} = b, size \\ 1) do
    group_key(a) == group_key(b) and
      (overlap?(a.timestamp, b.timestamp, size) or same_position?(a, b) or
         crosses?(a, b) or crosses?(b, a))
  end

  def same_position?(a, b) do
    a.recording_position != nil and a.recording_position == b.recording_position and
      a.policy_revision == b.policy_revision and
      a.source_participant_id == b.source_participant_id and
      a.payload == b.payload
  end

  # A newly attached listener can receive later packets from the same
  # buffered cue before the first listener confirms the preceding packets.
  # An earlier position that is confirmed later cannot follow its own
  # successor on the one recorded track. Never move PCM into a future slot.
  # Once the writer passed a gap, a late packet can occupy free time.
  # It cannot restore the original ordering or evict live audio.
  defp crosses?(a, b),
    do:
      not a.recording_backfill? and not b.recording_backfill? and
        a.timestamp > b.timestamp and prefer?(a, b)

  def prefer?(%{recording_position: {ref, i}} = a, %{recording_position: {ref, j}} = b)
      when is_reference(ref) do
    a.policy_revision == b.policy_revision and
      a.source_participant_id == b.source_participant_id and
      prefer_position?(i, a.recording_backfill?, j, b.recording_backfill?)
  end

  def prefer?(_, _), do: false

  @doc false
  def prefer_position?(i, late, j, other_late),
    do: if(late == other_late, do: i < j, else: other_late)

  def equivalent?(%{recording_position: {a, _}} = first, %{recording_position: {b, _}} = second)
      when is_reference(a) and is_reference(b), do: same_position?(first, second)

  def equivalent?(a, b), do: a.payload == b.payload

  @spec equivalent_max_order(NormalizedFrame.t(), %{String.t() => non_neg_integer()}) ::
          non_neg_integer()
  def equivalent_max_order(%NormalizedFrame{} = frame, connection_order)
      when is_map(connection_order) do
    stored = Map.get(frame, :recording_equivalent_max_order)
    fallback = Map.get(connection_order, frame.connection_id, 0)

    cond do
      is_integer(stored) and stored >= 0 -> stored
      true -> fallback
    end
  end

  @spec admission_order(String.t(), %{String.t() => non_neg_integer()}) :: non_neg_integer()
  def admission_order(connection_id, connection_order) when is_binary(connection_id) do
    Map.get(connection_order, connection_id, 0)
  end

  @spec track_equivalent(NormalizedFrame.t(), NormalizedFrame.t(), %{
          String.t() => non_neg_integer()
        }) :: NormalizedFrame.t()
  def track_equivalent(%NormalizedFrame{} = kept, %NormalizedFrame{} = incoming, connection_order)
      when is_map(connection_order) do
    if equivalent?(kept, incoming) do
      max_order =
        max(
          equivalent_max_order(kept, connection_order),
          admission_order(incoming.connection_id, connection_order)
        )

      %{
        kept
        | recording_equivalent_max_order: max_order,
          recording_window: earliest_window(kept.recording_window, incoming.recording_window)
      }
    else
      kept
    end
  end

  # Equal PCM can be confirmed on either transport. Listener selection is
  # independent of the earliest evidence that the audio was sent and finished.
  defp earliest_window(nil, window), do: window
  defp earliest_window(window, nil), do: window

  defp earliest_window({sent, finish}, {other_sent, other_finish}),
    do: {min(sent, other_sent), min(finish, other_finish)}

  @type resolution ::
          {:keep_first, non_neg_integer(), String.t()}
          | {:replace, non_neg_integer(), String.t()}
          | :distinct

  @spec resolve(
          NormalizedFrame.t(),
          NormalizedFrame.t(),
          %{String.t() => non_neg_integer()},
          pos_integer()
        ) ::
          resolution()
  def resolve(
        %NormalizedFrame{} = kept,
        %NormalizedFrame{} = incoming,
        connection_order,
        size \\ 1
      )
      when is_map(connection_order) do
    kept_selected = kept.recording_selected_connection_id || kept.connection_id

    cond do
      not same_group?(kept, incoming, size) ->
        :distinct

      equivalent?(kept, incoming) ->
        {:keep_first, 1, kept_selected}

      prefer?(kept, incoming) or prefer?(incoming, kept) ->
        choose(prefer?(incoming, kept), kept_selected, incoming)

      kept.payload == incoming.payload ->
        # Equal samples on different turns keep the earlier turn's identity.
        choose(incoming.timestamp < kept.timestamp, kept_selected, incoming)

      true ->
        kept_max = equivalent_max_order(kept, connection_order)
        incoming_order = admission_order(incoming.connection_id, connection_order)
        choose(incoming_order > kept_max, kept_selected, incoming)
    end
  end

  defp choose(true, _, incoming), do: {:replace, 1, incoming.connection_id}
  defp choose(false, kept_selected, _), do: {:keep_first, 1, kept_selected}
end
