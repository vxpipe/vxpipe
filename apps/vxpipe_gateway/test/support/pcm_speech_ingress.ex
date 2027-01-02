defmodule Vxpipe.Gateway.TestPCMSpeechIngress do
  @moduledoc false
  use GenServer

  def start_link(options), do: GenServer.start_link(__MODULE__, options)

  @impl true
  def init(options), do: {:ok, options}

  @impl true
  def handle_call({:push, frame}, _from, {observer, reject} = state) do
    result = if frame.sequence_number == reject, do: {:error, :queue_full}, else: :ok
    send(observer, {:speech_input, frame, result})
    {:reply, result, state}
  end
end
