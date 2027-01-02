defmodule Vxpipe.Calls.ArchiveRepository do
  @moduledoc "Persistence port for private call-history projections."

  alias Vxpipe.Calls.{CallFact, VariableSnapshot, VariableSnapshotHistory}

  @type context :: term()
  @type archive_record :: CallFact.t() | VariableSnapshot.t()

  @callback store_variable_snapshot(context(), VariableSnapshot.t()) ::
              {:ok, VariableSnapshot.t()} | {:error, term()}

  @callback fetch_variable_snapshots(context(), String.t(), String.t()) ::
              {:ok, VariableSnapshotHistory.t()} | {:error, term()}

  @callback store_call_fact(context(), CallFact.t()) ::
              {:ok, CallFact.t()} | {:error, term()}

  @doc "Returns opaque state for subsequent records on this stream after a successful write."
  @callback append_archive_record(context(), archive_record(), term()) ::
              {:ok, archive_record(), term()} | {:error, term()}

  @callback fetch_call_facts(context(), String.t(), String.t()) ::
              {:ok, [CallFact.t()]} | {:error, term()}

  @callback store_audio_quality(context(), map()) :: :ok | {:error, term()}
  @callback append_audio_quality(context(), map(), term()) :: {:ok, term()} | {:error, term()}
  @callback fetch_audio_quality(context(), String.t(), String.t(), pos_integer()) ::
              {:ok,
               %{
                 optional(:live_room) => {String.t(), String.t(), String.t()} | nil,
                 ended: boolean(),
                 streams: [%{observed_at: DateTime.t(), snapshot: map()}]
               }}
              | {:error, term()}
  @optional_callbacks append_archive_record: 3,
                      store_audio_quality: 2,
                      append_audio_quality: 3,
                      fetch_audio_quality: 4
end
