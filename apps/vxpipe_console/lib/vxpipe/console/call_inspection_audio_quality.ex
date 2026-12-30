defmodule Vxpipe.Console.CallInspectionAudioQuality do
  @moduledoc "Projects permitted stream measurements and relative duration into the inspection response."

  @quality_fields ~w(participant_id leg_id stream_epoch direction observation transport codec
    partial stale final expected missing jitter_ms peak_jitter_ms underruns missing_audio_ms buffer)a

  def put(response, :unavailable),
    do: Map.put(response, "audio_quality_unavailable", true)

  def put(response, []), do: response

  def put(response, streams) do
    rows =
      Enum.map(streams, fn stream ->
        stream
        |> Map.take(@quality_fields)
        |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
        |> Map.put("duration_ms", stream.end_ms - stream.start_ms)
      end)

    Map.put(response, "audio_quality", rows)
  end
end
