defmodule Vxpipe.CallEngine.Provider.MorseCodeSTT.Session do
  @moduledoc "Native raw-PCM Morse recognition; this provider does not recognize human speech."
  use GenServer
  @behaviour Vxpipe.CallEngine.Speech.STTProvider

  alias Vxpipe.CallEngine.Provider.MorseCode.Decoder
  alias Vxpipe.CallEngine.Speech.{Channel, Event}
  alias Vxpipe.Providers.MorseCode.STT

  @derive {Inspect, only: [:turn_ref]}
  defstruct [:decoder, :channel, :turn_ref, clip?: false, finished?: false]

  defdelegate offerings(), to: STT

  @impl true
  defdelegate models(), to: STT

  @impl true
  defdelegate configure(options), to: STT, as: :new

  @impl true
  def start_link(options),
    do: Vxpipe.CallEngine.Speech.STTProvider.start_link(__MODULE__, options)

  @impl true
  def push_audio(pid, audio), do: GenServer.call(pid, {:push_audio, audio}, 5_000)

  @impl true
  def finish_input(pid), do: GenServer.call(pid, :finish_input, 5_000)

  @impl true
  def close(pid) do
    GenServer.call(pid, :close, 5_000)
  catch
    :exit, {:noproc, _call} -> :ok
    :exit, {:normal, _call} -> :ok
  end

  @impl true
  def init(options) do
    descriptor = Keyword.fetch!(options, :descriptor)
    channel = Keyword.fetch!(options, :channel)

    clip? =
      match?(
        %{finite_input_deadline: deadline} when is_integer(deadline),
        Keyword.get(options, :allocation)
      )

    with {:ok, decoder} <- Decoder.new(descriptor.settings),
         :ok <- Channel.bind(channel),
         :ok <- Event.emit(channel, :ready, readiness: descriptor.readiness) do
      {:ok, %__MODULE__{decoder: decoder, channel: channel, clip?: clip?}}
    else
      _error -> {:stop, :initialization_failed}
    end
  end

  @impl true
  def handle_call({:push_audio, _audio}, _from, %{finished?: true} = state),
    do: {:reply, {:error, :session_failed}, state}

  def handle_call({:push_audio, audio}, _from, state) do
    with {:ok, decoder, events} <- Decoder.push(state.decoder, audio),
         {:ok, state} <- publish(events, %{state | decoder: decoder}) do
      {:reply, :ok, state}
    else
      {:error, reason} -> {:stop, :normal, {:error, reason}, state}
    end
  end

  def handle_call(:close, _from, state), do: {:stop, :normal, :ok, state}

  def handle_call(:finish_input, _from, %{finished?: true} = state), do: {:reply, :ok, state}

  def handle_call(:finish_input, _from, state) do
    result =
      if state.clip?, do: Decoder.flush_clip(state.decoder), else: Decoder.flush(state.decoder)

    case result do
      {:ok, decoder, events} ->
        with {:ok, state} <- publish(events, %{state | decoder: decoder}),
             :ok <- Event.emit(state.channel, :input_finished) do
          {:reply, :ok, %{state | finished?: true}}
        else
          _error -> {:reply, {:error, :session_failed}, state}
        end

      {:error, _reason} ->
        {:reply, {:error, :session_failed}, state}
    end
  end

  @impl true
  def format_status(status) do
    status
    |> Map.put(:state, :morse_stt_session)
    |> Map.put(:message, :redacted)
    |> Map.put(:reason, :redacted)
    |> Map.put(:log, [])
  end

  defp publish([], state), do: {:ok, state}

  defp publish([event | rest], state) do
    {kind, fields, state} = semantic(event, state)
    with :ok <- Event.emit(state.channel, kind, fields), do: publish(rest, state)
  end

  defp semantic(:started, state) do
    state = %{state | turn_ref: make_ref()}
    {:speech_started, [turn_ref: state.turn_ref], state}
  end

  defp semantic({:partial, text}, state),
    do: {:transcript, [turn_ref: state.turn_ref, text: text], state}

  defp semantic({:final, text}, state),
    do:
      {:turn_ended, [turn_ref: state.turn_ref, text: text, endpointing: :provider_gap],
       %{state | turn_ref: nil}}
end
