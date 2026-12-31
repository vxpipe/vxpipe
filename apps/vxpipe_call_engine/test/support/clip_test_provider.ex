defmodule Vxpipe.CallEngine.ClipTestProvider do
  @moduledoc false
  use GenServer
  @behaviour Vxpipe.CallEngine.Speech.STTProvider

  alias Vxpipe.CallEngine.Speech.{Channel, Event, STTOffering, STTProvider}

  @impl true
  def models, do: [STTOffering.public_model(offer())]

  def offer do
    %STTOffering{
      provider: :fixture,
      id: "clip",
      model: __MODULE__,
      variant: :english,
      name: "Buffered test stream",
      default: true,
      upstream: "clip",
      protocol: __MODULE__,
      encodings: [:linear16],
      controls: [:finite_input],
      max_hints: 1,
      vad: false
    }
  end

  def offerings do
    base = offer()

    {:ok,
     [
       base,
       %{base | id: "encoded", encodings: [:opus], default: false},
       %{base | id: "conversational", controls: [], default: false},
       %{base | id: "hybrid", controls: [:finite_input, :force_end_turn], default: false},
       %{
         base
         | id: "unbuffered",
           protocol: Vxpipe.CallEngine.Speech.SegmentProtocol,
           default: false
       },
       %{base | id: "mismatched", default: false}
     ]}
  end

  def languages(:english), do: ["en"]

  def features do
    %{
      readiness: :initialized,
      endpointing: :provider_gap,
      buffered_input?: true,
      controls: [:finite_input],
      encodings: [:linear16],
      max_hints: 1,
      boundary: :independent_segments
    }
  end

  @impl true
  def configure(options) do
    # Deliberately return the default model to test descriptor validation.
    options =
      if Keyword.get(options, :model) == "mismatched",
        do: Keyword.delete(options, :model),
        else: options

    {:ok, declared} = offerings()
    selected = Enum.find(declared, offer(), &(&1.id == Keyword.get(options, :model)))
    STTOffering.configure(selected, options)
  end

  @impl true
  def start_link(options), do: STTProvider.start_link(__MODULE__, options)
  @impl true
  def push_audio(pid, bytes), do: GenServer.call(pid, {:audio, bytes}, 5_000)
  @impl true
  def finish_input(pid), do: GenServer.call(pid, :finish, 5_000)
  @impl true
  def close(pid), do: GenServer.stop(pid)

  @impl true
  def input_activity(_pid, :ended), do: :ok

  @impl true
  def init(options) do
    channel = Keyword.fetch!(options, :channel)
    observer = Keyword.fetch!(Keyword.fetch!(options, :private), :observer)

    if Keyword.get(Keyword.fetch!(options, :private), :stall_start) do
      send(observer, {:initializing, self()})

      receive do
        :initialize -> :ok
      end
    end

    :ok = Channel.bind(channel)
    :ok = Event.emit(channel, :ready, readiness: :initialized)
    send(observer, {:allocated, self(), Keyword.fetch!(options, :allocation)})
    {:ok, %{observer: observer, channel: channel}}
  end

  @impl true
  def handle_call({:emit, kind, fields}, _from, state),
    do: {:reply, Event.emit(state.channel, kind, fields), state}

  def handle_call(input, from, state) do
    send(state.observer, {:clip_command, self(), input, from})
    {:noreply, state}
  end
end
