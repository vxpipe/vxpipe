defmodule Vxpipe.Providers.Google.STTSession do
  @moduledoc false

  use GenServer
  @behaviour Vxpipe.CallEngine.Speech.STTProvider

  alias Vxpipe.CallEngine.Speech.{Channel, Event, Recognition, SessionTree, STTProvider}
  alias Vxpipe.Providers.Google.{STT, STTSocket}

  @setup_timeout 15_000
  @renew_after 420_000
  @expire_after 570_000
  @settle_after 500
  @buffering [:draining, :sealed, :retiring, :connecting, :configuring]
  @maximum_pending_turns 8

  @derive {Inspect, only: [:ready?]}
  defstruct [
    :channel,
    :socket_supervisor,
    :config,
    :wire,
    :wire_monitor,
    :wire_module,
    :wire_options,
    :setup_timer,
    :renew_timer,
    :expire_timer,
    ready?: false,
    renewal: :idle,
    unconfirmed?: false,
    buffered: [],
    buffered_bytes: 0,
    active: nil,
    pending: []
  ]

  @impl true
  defdelegate models(), to: Vxpipe.Providers.Google.STT

  if module = Application.compile_env(:vxpipe_call_engine, :google_test_sessions) do
    defdelegate selection_only(), to: module, as: :recognizers
  end

  defdelegate offerings(), to: STT
  def wire_contract, do: [start_link: 1, send_audio: 2, send_control: 2, close: 1]

  @impl true
  def configure(options) do
    with {:ok, offer} <- STT.offering(options), do: Recognition.configure(offer, options)
  end

  @impl true
  def start_link(options), do: STTProvider.start_link(__MODULE__, options)

  @impl true
  def push_audio(pid, audio), do: GenServer.call(pid, {:push_audio, audio}, 5_000)

  # Local VAD finalization: `audioStreamEnd` flushes the current utterance while
  # model activity detection stays on; the next audio chunk resumes the stream.
  @impl true
  def input_activity(pid, :ended), do: GenServer.call(pid, :end_audio_stream, 5_000)

  @impl true
  def close(pid) do
    GenServer.call(pid, :close, 5_000)
  catch
    :exit, {:noproc, _call} -> :ok
    :exit, {:normal, _call} -> :ok
  end

  @impl true
  def init(options) do
    allocation = Keyword.fetch!(options, :allocation)
    descriptor = Keyword.fetch!(options, :descriptor)
    channel = options |> Keyword.fetch!(:channel) |> GenServer.whereis()
    private = Keyword.fetch!(options, :private)
    config = Keyword.fetch!(private, :config)
    wire_module = Keyword.get(private, :wire_module, STTSocket)
    wire_options = Keyword.get(private, :wire_options, [])

    with %STT{} <- config,
         {:ok, expected} <-
           configure(STT.settings(config)),
         true <- descriptor == expected,
         true <- is_atom(wire_module) and is_list(wire_options) and Keyword.keyword?(wire_options),
         :ok <- Channel.bind(channel) do
      {:ok,
       %__MODULE__{
         channel: channel,
         socket_supervisor: SessionTree.providers(allocation),
         config: config,
         wire_module: wire_module,
         wire_options: wire_options
       }, {:continue, :connect}}
    else
      _invalid -> {:stop, :initialization_failed}
    end
  end

  @impl true
  def handle_continue(:connect, state) do
    with {:ok, wire} <- start_socket(state, []),
         :ok <- state.wire_module.send_control(wire, JSON.encode!(STT.setup(state.config))) do
      timer = Process.send_after(self(), {:setup_timeout, wire}, @setup_timeout)
      {:noreply, %{state | wire: wire, wire_monitor: Process.monitor(wire), setup_timer: timer}}
    else
      _failure -> {:stop, {:shutdown, :session_failed}, state}
    end
  end

  @impl true
  def handle_call({:push_audio, audio}, _from, %{renewal: phase} = state)
      when phase in @buffering do
    case STT.encode_audio(audio) do
      {:ok, _} -> buffer_input(state, :binary.copy(audio), byte_size(audio))
      _ -> {:reply, {:error, :session_failed}, state}
    end
  end

  def handle_call({:push_audio, audio}, _from, %{ready?: true} = state) do
    with {:ok, _encoded} <- STT.encode_audio(audio),
         :ok <- state.wire_module.send_audio(state.wire, audio) do
      {:reply, :ok, %{state | unconfirmed?: true}}
    else
      {:error, :invalid_audio} -> {:reply, {:error, :session_failed}, state}
      _failure -> {:stop, {:shutdown, :session_failed}, {:error, :session_failed}, state}
    end
  end

  def handle_call({:push_audio, _audio}, _from, state),
    do: {:reply, {:error, :session_failed}, state}

  def handle_call(:end_audio_stream, _from, %{renewal: phase} = state) when phase in @buffering do
    case state.buffered do
      [audio | _] when is_binary(audio) -> buffer_input(state, :end, 0)
      _ -> {:reply, :ok, state}
    end
  end

  def handle_call(:end_audio_stream, _from, %{ready?: true, active: active} = state)
      when active != nil do
    case state.wire_module.send_control(state.wire, STT.audio_stream_end()) do
      :ok -> {:reply, :ok, state}
      _failure -> {:stop, {:shutdown, :session_failed}, {:error, :session_failed}, state}
    end
  end

  def handle_call(:end_audio_stream, _from, %{ready?: true} = state), do: {:reply, :ok, state}

  def handle_call(:end_audio_stream, _from, state),
    do: {:reply, {:error, :session_failed}, state}

  def handle_call(:close, _from, state) do
    if state.renewal not in [:retiring, :connecting], do: state.wire_module.close(state.wire)
    {:stop, :normal, :ok, state}
  end

  @impl true
  def handle_info(
        {:vxpipe_stt_transport, wire, _event},
        %{wire: wire, renewal: :retiring} = state
      ),
      do: {:noreply, state}

  def handle_info({:vxpipe_stt_transport, wire, {:message, payload}}, %{wire: wire} = state) do
    with {:ok, events} <- STT.decode(payload),
         {:ok, state} <- Enum.reduce_while(events, {:ok, state}, &reduce_event/2) do
      maybe_retire(state)
    else
      _failure -> fail(state)
    end
  end

  def handle_info({:vxpipe_socket_connected, wire}, %{wire: wire, renewal: :connecting} = state) do
    case state.wire_module.send_control(wire, JSON.encode!(STT.setup(state.config))) do
      :ok -> {:noreply, %{state | renewal: :configuring}}
      _ -> fail(state)
    end
  end

  def handle_info({:vxpipe_stt_transport, wire, {:closed, _reason}}, %{wire: wire} = state),
    do: fail(state)

  # A close request alone cannot prove the previous socket has gone away.
  def handle_info(
        {:DOWN, monitor, :process, wire, :normal},
        %{wire_monitor: monitor, wire: wire, renewal: :retiring} = state
      ) do
    case start_socket(state, deferred: true) do
      {:ok, next} ->
        Process.cancel_timer(state.expire_timer)
        timer = Process.send_after(self(), {:setup_timeout, next}, @setup_timeout)

        {:noreply,
         %{
           state
           | wire: next,
             wire_monitor: Process.monitor(next),
             renewal: :connecting,
             setup_timer: timer,
             expire_timer: nil
         }}

      _ ->
        fail(state)
    end
  end

  def handle_info(
        {:DOWN, monitor, :process, wire, _reason},
        %{wire_monitor: monitor, wire: wire} = state
      ),
      do: fail(state)

  def handle_info({:setup_timeout, wire}, %{wire: wire, setup_timer: timer} = state)
      when is_reference(timer), do: fail(state)

  def handle_info({:renew, wire}, %{ready?: true, wire: wire, renewal: :idle} = state),
    do: maybe_retire(%{state | renewal: :due})

  def handle_info({:settled, wire}, %{wire: wire, renewal: :draining} = state),
    do: maybe_retire(%{state | renewal: :sealed, unconfirmed?: false})

  def handle_info({:handoff_timeout, wire}, %{wire: wire, renewal: phase} = state)
      when phase in [:draining, :sealed, :retiring], do: fail(state)

  def handle_info({:expire, wire}, %{wire: wire} = state),
    do: {:stop, {:shutdown, :session_failed}, state}

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def format_status(status) do
    status
    |> Map.put(:state, :google_stt)
    |> Map.put(:message, :redacted)
    |> Map.put(:reason, :redacted)
    |> Map.put(:log, [])
  end

  defp reduce_event(event, {:ok, state}) do
    case publish(event, state) do
      {:ok, state} -> {:cont, {:ok, state}}
      {:error, _reason} = error -> {:halt, error}
    end
  end

  defp publish(:ready, %{ready?: false} = state) do
    Process.cancel_timer(state.setup_timer)

    with :ok <- Event.emit(state.channel, :ready, readiness: :provider_acknowledged) do
      {:ok, schedule_renewal(%{state | ready?: true, setup_timer: nil})}
    end
  end

  defp publish(:ready, %{renewal: :configuring} = state) do
    Process.cancel_timer(state.setup_timer)
    buffered = state.buffered

    state =
      %{state | setup_timer: nil, renewal: :idle, buffered: [], buffered_bytes: 0}
      |> schedule_renewal()

    Enum.reduce_while(Enum.reverse(buffered), {:ok, state}, &forward_input/2)
  end

  defp publish(:ready, state), do: {:ok, state}

  defp publish(_, %{renewal: phase}) when phase in [:connecting, :configuring],
    do: {:error, :unexpected_message}

  defp publish(:activity_start, %{active: nil} = state) do
    turn = make_ref()

    case Event.emit(state.channel, :speech_started, turn_ref: turn) do
      :ok -> {:ok, %{state | active: %{ref: turn, final: nil}}}
      :discarded -> {:ok, state}
      error -> error
    end
  end

  defp publish(:activity_start, _state), do: {:error, :overlapping_activity}

  defp publish(:activity_end, %{active: nil} = state), do: {:ok, state}

  defp publish(:activity_end, %{active: active, pending: pending} = state)
       when length(pending) < @maximum_pending_turns do
    finish_turn(%{state | active: nil, pending: pending ++ [active]})
  end

  defp publish(:activity_end, _state), do: {:error, :too_many_pending_turns}

  defp publish({:interim, text}, %{active: %{ref: turn}} = state) do
    emit(state, :transcript, turn_ref: turn, text: text)
  end

  defp publish({:interim, _text}, state), do: {:ok, state}

  defp publish({:final, text}, %{pending: [first | rest]} = state) do
    finish_turn(%{state | pending: [%{first | final: text} | rest]})
  end

  defp publish({:final, text}, %{active: %{final: nil} = active} = state),
    do: {:ok, %{state | active: %{active | final: text}}}

  defp publish({:final, _text}, state), do: {:ok, state}

  defp publish(:go_away, %{ready?: false}), do: {:error, :unexpected_message}
  defp publish(:go_away, %{renewal: :idle} = state), do: {:ok, %{state | renewal: :due}}
  defp publish(:go_away, state), do: {:ok, state}

  # Voice activity can lag submitted PCM. Seal input and allow late activity
  # to claim its turn. Silence has no acknowledgement on this protocol.
  defp maybe_retire(%{renewal: :due, active: nil, pending: [], unconfirmed?: true} = state) do
    case state.wire_module.send_control(state.wire, STT.audio_stream_end()) do
      :ok ->
        Process.send_after(self(), {:handoff_timeout, state.wire}, @setup_timeout)
        Process.send_after(self(), {:settled, state.wire}, @settle_after)
        {:noreply, %{state | renewal: :draining}}

      _ ->
        fail(state)
    end
  end

  defp maybe_retire(%{renewal: phase, active: nil, pending: []} = state)
       when phase in [:due, :sealed] do
    case state.wire_module.close(state.wire) do
      :ok ->
        Process.send_after(self(), {:handoff_timeout, state.wire}, @setup_timeout)
        {:noreply, %{state | renewal: :retiring}}

      _ ->
        fail(state)
    end
  end

  defp maybe_retire(state), do: {:noreply, state}

  # Two seconds at 16 kHz, mono linear16, with a separate message bound.
  @doc false
  def fits?(bytes, count), do: bytes <= 64_000 and count <= 200

  defp buffer_input(state, item, bytes) do
    total = state.buffered_bytes + bytes

    if fits?(total, length(state.buffered) + 1) do
      {:reply, :ok, %{state | buffered: [item | state.buffered], buffered_bytes: total}}
    else
      {:stop, {:shutdown, :session_failed}, {:error, :session_failed}, state}
    end
  end

  defp forward_input(item, {:ok, state}) do
    result =
      case item do
        :end -> state.wire_module.send_control(state.wire, STT.audio_stream_end())
        audio -> state.wire_module.send_audio(state.wire, audio)
      end

    case result do
      :ok -> {:cont, {:ok, %{state | unconfirmed?: state.unconfirmed? or item != :end}}}
      _ -> {:halt, {:error, :session_failed}}
    end
  end

  defp fail(state), do: {:stop, {:shutdown, :session_failed}, state}

  defp schedule_renewal(state) do
    if state.renew_timer, do: Process.cancel_timer(state.renew_timer)
    if state.expire_timer, do: Process.cancel_timer(state.expire_timer)

    %{
      state
      | renew_timer: Process.send_after(self(), {:renew, state.wire}, @renew_after),
        expire_timer: Process.send_after(self(), {:expire, state.wire}, @expire_after)
    }
  end

  defp finish_turn(%{pending: [%{ref: turn, final: text} | rest]} = state)
       when is_binary(text) do
    with {:ok, state} <-
           emit(state, :turn_ended,
             turn_ref: turn,
             text: text,
             endpointing: :provider_semantic
           ) do
      {:ok, %{state | pending: rest}}
    end
  end

  defp finish_turn(state), do: {:ok, state}

  defp emit(state, kind, fields) do
    case Event.emit(state.channel, kind, fields) do
      :ok -> {:ok, state}
      :discarded -> {:ok, state}
      error -> error
    end
  end

  defp start_socket(state, extra) do
    options =
      [
        owner: self(),
        connection: STT.connection_options(state.config),
        transport_options: state.wire_options
      ] ++ extra

    DynamicSupervisor.start_child(state.socket_supervisor, %{
      id: state.wire_module,
      start: {state.wire_module, :start_link, [options]},
      restart: :temporary,
      shutdown: :brutal_kill
    })
  end
end
