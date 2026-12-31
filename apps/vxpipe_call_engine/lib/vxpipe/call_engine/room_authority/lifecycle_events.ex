defmodule Vxpipe.CallEngine.RoomAuthority.LifecycleEvents do
  @moduledoc false

  alias Vxpipe.CallEngine.RoomAuthority.{CallerIdle, ConnectionLifecycle, EndCall}

  def handle(:readiness, %{startup_ready?: false} = state) do
    ConnectionLifecycle.notify(state.connections, :call_start_failed)
    {:stop, {:shutdown, :startup_readiness_timeout}, state}
  end

  def handle({:startup_failure, reason}, %{startup_ready?: false} = state) do
    ConnectionLifecycle.notify(state.connections, :call_start_failed)
    {:stop, {:shutdown, {:startup_failure, reason}}, state}
  end

  def handle({:idle, token}, state), do: {:noreply, CallerIdle.notify(token, state)}

  def handle(:max_duration, state) do
    ConnectionLifecycle.notify(state.connections, :maximum_duration_reached)

    {:stop, {:shutdown, :maximum_duration_reached},
     EndCall.complete(state, :maximum_duration_reached)}
  end

  def handle(_event, state), do: {:noreply, state}
end
