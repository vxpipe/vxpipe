defmodule Vxpipe.CallEngine.RoomAuthority.TextCapability do
  @moduledoc false

  alias Vxpipe.CallEngine.AgentRuntime.Coordinator, as: AgentRuntimeCoordinator
  alias Vxpipe.CallEngine.RoomAuthority.{ConnectionLifecycle, State}

  # Voice and participant DOWNs can arrive in either order. The first loss
  # must reach callers immediately. Remember only those exact attachments
  # on this activation so later callers and replacement agents still hear it.
  def voice_lost(%State{connections: connections, text_capability: text} = state) do
    ConnectionLifecycle.notify(connections, :agent_unavailable)

    binding =
      with %{participant_id: id, participant_supervisor: supervisor} <-
             state.text_to_speech_capability,
           %{participant_id: ^id} <- text,
           {:ok, ^supervisor} <- Map.fetch(state.participant_supervisors, id) do
        notified = for {_, %{attachment: ref}} <- connections, into: MapSet.new(), do: ref
        Map.put(text, :voice_notified, notified)
      else
        _ -> text
      end

    %{state | text_capability: binding, text_to_speech_capability: nil}
  end

  def notify_departure(%State{connections: connections, text_capability: text}) do
    notified = Map.get(text, :voice_notified, MapSet.new())

    remaining =
      Map.reject(connections, fn {_, connection} ->
        MapSet.member?(notified, Map.get(connection, :attachment))
      end)

    ConnectionLifecycle.notify(remaining, :agent_unavailable)
  end

  @spec ready?(State.t()) :: boolean()
  def ready?(%State{text_capability: nil}), do: false

  def ready?(%State{} = state) do
    MapSet.member?(state.participant_ids, state.text_capability.participant_id)
  end

  @spec current?(State.t(), pid()) :: boolean()
  def current?(%State{text_capability: nil}, _capability), do: false

  def current?(%State{} = state, capability) do
    GenServer.whereis(state.text_capability.pid) == capability
  rescue
    _exception -> false
  end

  @spec respond(map(), struct()) :: :ok | {:error, term()}
  def respond(%{module: module, pid: capability}, command) do
    module.respond(capability, command)
  end

  @spec fixed_greeting(map(), struct(), String.t()) :: :ok | {:error, term()}
  def fixed_greeting(%{module: AgentRuntimeCoordinator, pid: capability}, command, text) do
    AgentRuntimeCoordinator.fixed_greeting(capability, command, text)
  end

  @spec generated_greeting(map(), struct()) :: :ok | {:error, term()}
  def generated_greeting(%{module: AgentRuntimeCoordinator, pid: capability}, command) do
    AgentRuntimeCoordinator.generated_greeting(capability, command)
  end

  @spec caller_idle(map(), struct()) :: :ok | {:error, term()}
  def caller_idle(%{module: AgentRuntimeCoordinator, pid: capability}, command) do
    AgentRuntimeCoordinator.caller_idle(capability, command)
  end

  def caller_idle(_capability, _command), do: {:error, :unavailable}

  @spec stop(State.t()) :: :ok | {:error, term()}
  def stop(%State{text_capability: %{module: AgentRuntimeCoordinator}}), do: :ok

  def stop(%State{} = state) do
    Vxpipe.CallEngine.RoomCapabilitySupervisor.stop_capability(
      state.snapshot.incarnation_id,
      state.text_capability.pid
    )
  end
end
