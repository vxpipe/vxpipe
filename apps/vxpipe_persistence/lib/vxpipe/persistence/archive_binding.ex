defmodule Vxpipe.Persistence.ArchiveBinding do
  @moduledoc false

  alias Vxpipe.Persistence.Schema.Call

  @enforce_keys [:repo, :row_id, :tenant_key, :call_id, :room_id, :incarnation_id]
  @derive {Inspect, only: []}
  defstruct @enforce_keys

  def new(repo, %Call{incarnation_binding_verified: true} = call, tenant_key) do
    %__MODULE__{
      repo: repo,
      row_id: call.id,
      tenant_key: tenant_key,
      call_id: call.public_id,
      room_id: call.room_id,
      incarnation_id: call.incarnation_id
    }
  end

  def check(%__MODULE__{} = binding, repo, record) do
    cond do
      binding.repo != repo or binding.tenant_key != record.tenant_key or
          binding.call_id != record.call_id ->
        {:error, :call_not_found}

      binding.room_id != record.room_id ->
        {:error, :call_room_mismatch}

      binding.incarnation_id != record.incarnation_id ->
        {:error, :call_incarnation_mismatch}

      true ->
        :ok
    end
  end
end
