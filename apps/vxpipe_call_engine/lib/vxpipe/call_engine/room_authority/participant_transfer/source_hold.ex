defmodule Vxpipe.CallEngine.RoomAuthority.ParticipantTransfer.SourceHold do
  @moduledoc """
  The handoff worker must observe a confirmed microphone hold before preparing
  the new graph. The original source may still retire on acknowledgement.
  """

  alias Vxpipe.CallEngine.RoomAuthority
  alias Vxpipe.CallEngine.Readiness.{Probe, RoomInventory}

  def await_binding(authority, scope) do
    case remaining(scope) do
      0 ->
        {:error, :deadline_elapsed}

      timeout ->
        case RoomAuthority.readiness_binding(authority, timeout) do
          {:ok, %{source_hold: :pending}} ->
            receive do
            after
              min(remaining(scope), 10) -> await_binding(authority, scope)
            end

          {:ok, %{source_hold: :failed}} ->
            {:error, :source_unavailable}

          result ->
            result
        end
    end
  end

  def release(connection, id, scope, inventory) do
    demand = Map.fetch!(inventory.inventory.connections, id).demand

    case inventory.binding.source_hold do
      {^id, token} when is_reference(token) ->
        connection.adapter.release(
          connection,
          scope,
          Keyword.put(demand, :source_hold_token, token)
        )

      status when status in [:failed, :pending] ->
        {:error, :source_unavailable}

      _other ->
        connection.adapter.release(connection, scope, demand)
    end
  end

  # Run on the original phase owner. An arm may take several seconds.
  # Verify the same resources without retrying any adapter release.
  def verify(phase, %{release_inventory: inventory, scope: scope} = ready) do
    with :ok <- validate(phase.authority, inventory, scope),
         timeout when timeout > 0 <- remaining(scope),
         :ok <- Probe.verify(ready.graph.resources, timeout),
         :ok <- validate(phase.authority, inventory, scope) do
      {:ok, ready}
    else
      0 -> {:error, :deadline_elapsed}
      error -> error
    end
  end

  defp validate(authority, inventory, scope) do
    case remaining(scope) do
      0 -> {:error, :deadline_elapsed}
      timeout -> RoomInventory.validate(authority, inventory, timeout)
    end
  end

  defp remaining(scope), do: max(scope.deadline_ms - System.monotonic_time(:millisecond), 0)
end
