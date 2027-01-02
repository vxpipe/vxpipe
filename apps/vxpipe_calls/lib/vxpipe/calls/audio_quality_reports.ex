defmodule Vxpipe.Calls.AudioQualityReports do
  @moduledoc "Tenant-scoped latest observations for live and archived calls."
  alias Vxpipe.CallEngine.AudioQuality
  alias Vxpipe.Calls.{CallReadAccess, Repositories}

  @limit 128
  @stale_ms 5_000
  @overdue_ms AudioQuality.checkpoint_interval_ms() + @stale_ms
  @enum_fields [:transport, :direction, :observation, :codec]
  @enum_values Map.new(
                 ~w(sip webrtc websocket inbound outbound local remote pcmu g722 opus)a,
                 &{Atom.to_string(&1), &1}
               )

  def store(record, options) do
    with {:ok, _binding} <- append(record, nil, options), do: :ok
  end

  def append(%AudioQuality{} = record, stream, options) do
    with true <- AudioQuality.valid?(record.snapshot),
         {:ok, repository} <- Repositories.fetch(options, :archive_repository) do
      snapshot = map_enums(record.snapshot, &Atom.to_string/1)

      projection = %{
        tenant_key: record.tenant_id,
        call_id: record.call_id,
        room_id: record.room_id,
        incarnation_id: record.incarnation_id,
        observed_at: record.observed_at,
        snapshot: snapshot
      }

      {module, _} = repository

      if Code.ensure_loaded?(module) and function_exported?(module, :append_audio_quality, 3) do
        Repositories.call(repository, :append_audio_quality, [projection, stream])
      else
        with :ok <- optional_call(repository, :store_audio_quality, [projection]), do: {:ok, nil}
      end
    else
      false -> {:error, :invalid_audio_quality}
      error -> error
    end
  end

  def fetch(authority, call_id, options)
      when is_binary(call_id) and byte_size(call_id) in 1..256 and is_list(options) do
    with {:ok, tenant} <- CallReadAccess.tenant_key(authority, :invalid_audio_quality_request),
         {:ok, repository} <- Repositories.fetch(options, :archive_repository),
         {:ok, result} <-
           optional_call(repository, :fetch_audio_quality, [tenant, call_id, @limit + 1]) do
      live = live_snapshots(result, tenant)
      project(result, call_id, live, DateTime.utc_now())
    end
  end

  def fetch(_authority, _call_id, _options), do: {:error, :invalid_audio_quality_request}

  defp optional_call({module, _} = repository, function, args) do
    if Code.ensure_loaded?(module) and function_exported?(module, function, length(args) + 1),
      do: Repositories.call(repository, function, args),
      else: {:error, :repository_unavailable}
  end

  # Only an authorized repository result can supply a verified room.
  defp live_snapshots(%{ended: false, live_room: {call_id, room, incarnation}}, tenant)
       when is_binary(call_id) and is_binary(room) and is_binary(incarnation) do
    {tenant, call_id, room, incarnation}
    |> AudioQuality.Live.snapshots(@limit + 1)
    |> Enum.filter(&AudioQuality.valid?/1)
    |> Enum.map(&map_enums(&1, fn value -> Atom.to_string(value) end))
  end

  defp live_snapshots(_result, _tenant), do: []

  defp project(%{streams: records, ended: ended}, call_id, live, now) do
    if Enum.all?(records, &valid_record?/1) do
      {records, overflow} = merge(records, live, now) |> Enum.split(@limit)
      # Console assigns leg numbers in display order. A first checkpoint
      # must not renumber the same streams in database insertion order.
      streams =
        records
        |> Enum.sort_by(&{&1.snapshot.start_ms, AudioQuality.stream_key(&1.snapshot)})
        |> Enum.map(&project_stream(&1, ended, overflow != [], now))

      {:ok, %{call_id: call_id, streams: streams}}
    else
      {:error, :invalid_audio_quality}
    end
  end

  defp merge(records, [], _now), do: records

  defp merge(records, live, now) do
    previews = Map.new(live, &{AudioQuality.stream_key(&1), &1})
    saved = Map.new(records, &{AudioQuality.stream_key(&1.snapshot), &1})

    # Reserve space for active streams before truncating a long call.
    active = Enum.map(previews, fn {key, sample} -> latest(Map.get(saved, key), sample, now) end)
    active ++ Enum.reject(records, &Map.has_key?(previews, AudioQuality.stream_key(&1.snapshot)))
  end

  defp latest(nil, sample, now), do: %{observed_at: now, snapshot: sample}

  defp latest(%{snapshot: prior} = saved, sample, now) do
    if use_preview?(prior.final, prior.sequence, sample.sequence) do
      %{observed_at: now, snapshot: %{sample | partial: prior.partial or sample.partial}}
    else
      saved
    end
  end

  @doc false
  def use_preview?(final, saved, preview), do: not final and preview > saved

  defp valid_record?(%{observed_at: %DateTime{}, snapshot: snapshot}) when is_map(snapshot) do
    snapshot |> map_enums(&Map.get(@enum_values, &1)) |> AudioQuality.valid?()
  end

  defp valid_record?(_record), do: false

  defp map_enums(snapshot, fun) do
    Enum.reduce(@enum_fields, snapshot, fn key, acc ->
      Map.update(acc, key, nil, fun)
    end)
  end

  defp project_stream(%{observed_at: at, snapshot: snapshot}, ended, truncated, now) do
    age = DateTime.diff(now, at, :millisecond)
    expired = not snapshot.final and age >= @stale_ms
    partial = snapshot.partial or truncated or incomplete?(snapshot.final, ended, overdue?(age))
    %{snapshot | stale: snapshot.stale or expired, partial: partial}
  end

  @doc false
  def overdue?(age_ms), do: age_ms >= @overdue_ms

  @doc false
  def incomplete?(final, ended, overdue), do: not final and (ended or overdue)
end
