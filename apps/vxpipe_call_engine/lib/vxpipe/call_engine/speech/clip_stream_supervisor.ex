defmodule Vxpipe.CallEngine.Speech.ClipStreamSupervisor do
  @moduledoc "Keeps the agent socket and its owner together across individual recognition jobs."
  use Supervisor
  alias Vxpipe.CallEngine.Speech.CapabilityTree

  def start_link(options), do: Supervisor.start_link(__MODULE__, options)

  @impl true
  def init(options) do
    sockets = CapabilityTree.address({self(), :clip_sockets})
    module = Keyword.fetch!(options, :module)

    Supervisor.init(
      [
        {DynamicSupervisor, name: sockets, strategy: :one_for_one, max_children: 1},
        {module, name: Keyword.fetch!(options, :name), sockets: sockets}
      ],
      strategy: :one_for_all
    )
  end
end
