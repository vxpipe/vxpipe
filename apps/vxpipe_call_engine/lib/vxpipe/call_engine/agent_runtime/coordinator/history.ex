defmodule Vxpipe.CallEngine.AgentRuntime.Coordinator.History do
  @moduledoc false

  alias Vxpipe.CallEngine.Command.{ContinueAgent, SendText}

  @derive {Inspect, only: [:maximum_entries]}
  @enforce_keys [:entries, :maximum_entries]
  defstruct @enforce_keys

  @type identity :: {String.t(), String.t(), String.t()}
  @type entry :: {identity(), map()}
  @type t :: %__MODULE__{entries: [entry()], maximum_entries: pos_integer()}

  @spec new(pos_integer()) :: t()
  def new(maximum_entries) when is_integer(maximum_entries) and maximum_entries > 0 do
    %__MODULE__{entries: [], maximum_entries: maximum_entries}
  end

  @spec record(t(), SendText.t() | ContinueAgent.t(), map()) :: t()
  def record(%__MODULE__{} = history, command, correlation) when is_map(correlation) do
    identity = identity(command)

    entries =
      history.entries
      |> Enum.reject(fn {existing, _correlation} -> existing == identity end)
      |> then(&[{identity, correlation} | &1])
      |> Enum.take(history.maximum_entries)

    %{history | entries: entries}
  end

  @spec select(t(), [identity()]) :: {[map()], t()}
  def select(%__MODULE__{} = history, identities) when is_list(identities) do
    selected = MapSet.new(identities)

    {discarded, retained} =
      Enum.split_with(history.entries, fn {identity, _correlation} ->
        MapSet.member?(selected, identity)
      end)

    correlations = Enum.map(discarded, fn {_identity, correlation} -> correlation end)
    {correlations, %{history | entries: retained}}
  end

  # A room interrupt names the turns the room will settle itself if it gets
  # the reply. Keep the notification in case the interrupt call times out.
  @spec interruption_reason(:host_settled | :generated, SendText.t() | ContinueAgent.t(), [
          identity()
        ]) ::
          :room_interrupted | :interrupted
  def interruption_reason(mode, %SendText{} = command, turns) do
    if room_settles?(mode, identity(command), turns), do: :room_interrupted, else: :interrupted
  end

  def interruption_reason(_, %ContinueAgent{}, _), do: :interrupted

  @doc false
  def room_settles?(:host_settled, key, [key | _]), do: true
  def room_settles?(:host_settled, key, [_ | rest]), do: room_settles?(:host_settled, key, rest)
  def room_settles?(_, _, _), do: false

  defp identity(%module{} = command) when module in [SendText, ContinueAgent] do
    {command.connection_id, command.correlation_id, command.id}
  end
end
