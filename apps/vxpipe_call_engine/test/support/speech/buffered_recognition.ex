defmodule Vxpipe.CallEngine.Speech.BufferedRecognition do
  @moduledoc "Private test session with caller-controlled ordered clip acknowledgements."
  use GenServer
  @behaviour Vxpipe.CallEngine.Speech.STTProvider
  alias Vxpipe.CallEngine.Speech.{
    Channel,
    Event,
    Models,
    NativeWire,
    Offering,
    Recognition,
    STTProvider
  }

  @id "test-buffered"
  @derive {Inspect, only: [:model]}
  defstruct [:model, :api_key, :public, :speech_ref]

  def offerings,
    do:
      Offering.direct(:stt, :google, __MODULE__, [
        Offering.entry(@id, Models.SonioxSTT, :v6, true),
        Offering.entry("test-streamed", Models.SonioxSTT, :v6, false)
      ])

  def speech_protocol do
    %{
      capability: :stt,
      session: __MODULE__,
      auth: :api_key,
      input: Recognition,
      transport: {:wire, NativeWire},
      controls: [:finite_input],
      max_hints: :all,
      vad: true,
      buffered_input?: true,
      streaming_agent_models: ["test-streamed"],
      boundary:
        {:direct, :google, __MODULE__,
         [
           {@id, @id, Models.SonioxSTT, :v6},
           {"test-streamed", "test-streamed", Models.SonioxSTT, :v6}
         ]},
      provenance: :locally_measured,
      readiness: :initialized,
      endpointing: :provider_semantic
    }
  end

  def wire_contract, do: [start_link: 1, configure: 2, send_audio: 2]

  def new(options) do
    {key, public} = Keyword.pop(options, :api_key)

    with true <- is_binary(key),
         {:ok, _} <- configure(public) do
      {:ok, %__MODULE__{model: Keyword.get(public, :model, @id), public: public, api_key: key}}
    end
  end

  def settings(%__MODULE__{} = config), do: config.public
  def settings(public), do: Map.to_list(public)

  @impl true
  def models, do: Offering.models(__MODULE__)
  @impl true
  def configure(options) do
    with {:ok, offer} <- Offering.for_options(__MODULE__, options, @id),
         do: Recognition.configure(offer, options)
  end

  @impl true
  def start_link(options), do: STTProvider.start_link(__MODULE__, options)
  @impl true
  def push_audio(pid, pcm), do: GenServer.call(pid, {:audio, pcm})
  @impl true
  def finish_input(pid), do: GenServer.call(pid, :finish)
  @impl true
  def close(pid), do: GenServer.stop(pid)

  @impl true
  def init(options) do
    channel = options |> Keyword.fetch!(:channel) |> GenServer.whereis()

    observer =
      options
      |> Keyword.fetch!(:private)
      |> Keyword.fetch!(:wire_options)
      |> Keyword.fetch!(:observer)

    :ok = Channel.bind(channel)
    send(observer, {:allocated, self(), Keyword.fetch!(options, :allocation)})
    :ok = Event.emit(channel, :ready, readiness: :initialized)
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
