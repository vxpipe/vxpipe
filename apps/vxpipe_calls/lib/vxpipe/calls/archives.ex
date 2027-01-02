defmodule Vxpipe.Calls.Archives do
  @moduledoc "Database-neutral private call-history workflows."

  alias Vxpipe.Calls.{
    CallFact,
    CallHistory,
    CallReadAccess,
    PublicationTriggers,
    Repositories,
    VariableSnapshot
  }

  @spec store_call_fact(CallFact.t(), keyword()) ::
          {:ok, CallFact.t()} | {:error, term()}
  def store_call_fact(%CallFact{} = fact, options) when is_list(options) do
    with {:ok, repository} <- Repositories.fetch(options, :archive_repository),
         {:ok, stored} <- Repositories.call(repository, :store_call_fact, [fact]) do
      maybe_request_publication(stored, options)
      {:ok, stored}
    end
  end

  def store_call_fact(_fact, _options), do: {:error, :invalid_call_fact}

  @doc false
  def append_archive_record(record, stream, options)
      when is_struct(record, CallFact) or is_struct(record, VariableSnapshot) do
    with {:ok, repository} <- Repositories.fetch(options, :archive_repository),
         {:ok, stored, next} <- append(repository, record, stream) do
      maybe_request_publication(stored, options)
      {:ok, stored, next}
    end
  end

  defp append({module, _} = repository, record, stream) do
    if Code.ensure_loaded?(module) and function_exported?(module, :append_archive_record, 3) do
      Repositories.call(repository, :append_archive_record, [record, stream])
    else
      operation =
        if is_struct(record, CallFact), do: :store_call_fact, else: :store_variable_snapshot

      with {:ok, stored} <- Repositories.call(repository, operation, [record]),
           do: {:ok, stored, nil}
    end
  end

  @spec store_variable_snapshot(VariableSnapshot.t(), keyword()) ::
          {:ok, VariableSnapshot.t()} | {:error, term()}
  def store_variable_snapshot(%VariableSnapshot{} = snapshot, options) when is_list(options) do
    with {:ok, repository} <- Repositories.fetch(options, :archive_repository) do
      Repositories.call(repository, :store_variable_snapshot, [snapshot])
    end
  end

  def store_variable_snapshot(_snapshot, _options), do: {:error, :invalid_variable_snapshot}

  @spec fetch_variable_snapshots(CallReadAccess.authority(), String.t(), keyword()) ::
          {:ok, Vxpipe.Calls.VariableSnapshotHistory.t()} | {:error, term()}
  def fetch_variable_snapshots(authority, call_id, options)
      when is_binary(call_id) and is_list(options) do
    with {:ok, tenant_key} <- CallReadAccess.tenant_key(authority, :invalid_archive_request),
         {:ok, repository} <- Repositories.fetch(options, :archive_repository) do
      Repositories.call(repository, :fetch_variable_snapshots, [tenant_key, call_id])
    end
  end

  def fetch_variable_snapshots(_principal, _call_id, _options),
    do: {:error, :invalid_archive_request}

  @spec fetch_call_facts(CallReadAccess.authority(), String.t(), keyword()) ::
          {:ok, [CallFact.t()]} | {:error, term()}
  def fetch_call_facts(authority, call_id, options)
      when is_binary(call_id) and is_list(options) do
    with {:ok, tenant_key} <- CallReadAccess.tenant_key(authority, :invalid_archive_request),
         {:ok, repository} <- Repositories.fetch(options, :archive_repository) do
      Repositories.call(repository, :fetch_call_facts, [tenant_key, call_id])
    end
  end

  def fetch_call_facts(_principal, _call_id, _options),
    do: {:error, :invalid_archive_request}

  @spec fetch_call_history(CallReadAccess.authority(), String.t(), keyword()) ::
          {:ok, CallHistory.t()} | {:error, term()}
  def fetch_call_history(authority, call_id, options)
      when is_binary(call_id) and is_list(options) do
    with {:ok, tenant_key} <- CallReadAccess.tenant_key(authority, :invalid_archive_request),
         {:ok, repository} <- Repositories.fetch(options, :archive_repository),
         {:ok, facts} <-
           Repositories.call(repository, :fetch_call_facts, [tenant_key, call_id]),
         {:ok, variable_snapshots} <-
           Repositories.call(repository, :fetch_variable_snapshots, [
             tenant_key,
             call_id
           ]) do
      {:ok, CallHistory.new(facts, variable_snapshots)}
    end
  end

  def fetch_call_history(_principal, _call_id, _options),
    do: {:error, :invalid_archive_request}

  defp maybe_request_publication(%CallFact{kind: :archive_stream_closed} = fact, options) do
    _result = PublicationTriggers.request(fact.tenant_key, fact.call_id, options)
    :ok
  end

  defp maybe_request_publication(_fact, _options), do: :ok
end
