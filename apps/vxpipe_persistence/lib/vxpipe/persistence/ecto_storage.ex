defmodule Vxpipe.Persistence.EctoStorage do
  @moduledoc "Projects private engine archive facts through Calls-owned workflows."

  @behaviour Vxpipe.CallEngine.Archive.Writer
  @behaviour Vxpipe.Artifacts.Metadata.Writer

  alias Vxpipe.Artifacts.Result, as: ArtifactResult
  alias Vxpipe.Calls
  alias Vxpipe.Calls.{CallFact, EngineArchiveProjection, UsageObservationProjection}
  alias Vxpipe.Persistence.ArtifactResultProjection

  @terminal_errors [
    :ambiguous_cumulative_order,
    :call_incarnation_mismatch,
    :call_room_mismatch,
    :call_fact_conflict,
    :call_fact_insert_failed,
    :call_fact_sequence_conflict,
    :call_end_conflict,
    :outgoing_lifecycle_conflict,
    :call_artifact_conflict,
    :call_artifact_insert_failed,
    :call_not_found,
    :call_not_started,
    :conflicting_delivery,
    :invalid_variable_snapshot,
    :invalid_usage_amount,
    :invalid_usage_observation,
    :invalid_usage_observation_fact,
    :mixed_calls,
    :mixed_measurement_modes,
    :usage_amount_delete_failed,
    :usage_amount_insert_failed,
    :usage_observation_conflict,
    :usage_observation_insert_failed,
    :invalid_call_artifact,
    :invalid_call_fact,
    :invalid_audio_quality,
    :variable_snapshot_conflict,
    :variable_snapshot_revision_conflict
  ]

  @impl true
  def write(options, %Vxpipe.CallEngine.AudioQuality{} = record) when is_list(options) do
    case Calls.archive_audio_quality(record, options) do
      :ok -> :ok
      {:error, reason} when reason in @terminal_errors -> {:discard, reason}
      {:error, reason} -> {:retry, reason}
    end
  end

  def write(options, record) when is_list(options) do
    with {:ok, _stream} <- write_stream(options, record, nil), do: :ok
  end

  def write(_options, _unsupported), do: {:discard, :unsupported_archive_fact}

  @impl true
  def write_stream(options, %Vxpipe.CallEngine.AudioQuality{} = record, _stream),
    do: write(options, record)

  def write_stream(options, record, stream) do
    with {:ok, projected} <- EngineArchiveProjection.project(record),
         {:ok, stored, next} <- Calls.append_archive_record(projected, stream, options),
         :ok <- project_usage(stored, options) do
      {:ok, next}
    else
      {:error, reason} when reason in @terminal_errors -> {:discard, reason}
      {:error, :unsupported_engine_record} -> {:discard, :unsupported_archive_fact}
      {:error, reason} -> {:retry, reason}
    end
  end

  @impl Vxpipe.Artifacts.Metadata.Writer
  def store_metadata(options, %ArtifactResult{} = result) when is_list(options) do
    result
    |> ArtifactResultProjection.project()
    |> store_call_artifact(options)
  end

  defp project_usage(%CallFact{kind: :usage_observed} = fact, options) do
    with {:ok, observation} <- UsageObservationProjection.project(fact),
         {:ok, _stored} <- Calls.store_usage_observation(observation, options) do
      :ok
    end
  end

  defp project_usage(_record, _options), do: :ok

  defp store_call_artifact({:ok, artifact}, options) do
    case Calls.archive_call_artifact(artifact, options) do
      {:ok, _stored} -> :ok
      {:error, reason} when reason in @terminal_errors -> {:discard, reason}
      {:error, reason} -> {:retry, reason}
    end
  end

  defp store_call_artifact({:error, reason}, _options), do: {:discard, reason}
end
