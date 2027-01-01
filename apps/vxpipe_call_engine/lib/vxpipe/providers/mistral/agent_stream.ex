defmodule Vxpipe.Providers.Mistral.AgentStream do
  @moduledoc """
  Owns one Voxtral connection for an agent. The playout boundary is the only
  endpoint. A flush has no upstream ID, so exactly one job may own the wire
  until its acknowledgement. Losing that job invalidates the wire.
  """
  use GenServer
  alias Vxpipe.Providers.Mistral.{STT, STTSocket}

  @derive {Inspect, only: [:phase]}
  defstruct [
    :sockets,
    :wire,
    :module,
    :identity,
    :settings,
    :lease,
    :allowed?,
    :timer,
    phase: :idle
  ]

  def start_link(options),
    do:
      GenServer.start_link(__MODULE__, Keyword.fetch!(options, :sockets),
        name: Keyword.fetch!(options, :name)
      )

  def warm(private),
    do: GenServer.cast(Keyword.fetch!(private, :agent_stream), {:warm, private})

  def revoke(private), do: GenServer.cast(Keyword.fetch!(private, :agent_stream), :revoke)

  def attach(pid, config, module, options, allowed?) do
    GenServer.call(pid, {:attach, config, module, options, allowed?}, 5_000)
  catch
    :exit, _ -> {:error, :session_failed}
  end

  def send_audio(pid, audio), do: GenServer.call(pid, {:audio, audio}, 5_000)
  def finish_input(pid), do: GenServer.call(pid, :flush, 5_000)

  @impl true
  def init(sockets), do: {:ok, %__MODULE__{sockets: sockets}}

  @impl true
  def handle_cast({:warm, private}, %{phase: :idle} = state) do
    config = Keyword.fetch!(private, :config)
    module = Keyword.get(private, :wire_module, STTSocket)
    {:noreply, open(state, config, module, Keyword.get(private, :wire_options, []))}
  end

  def handle_cast({:warm, _}, state), do: {:noreply, state}
  def handle_cast(:revoke, state), do: {:noreply, retire(state)}

  defp open(state, config, module, options) do
    args = [
      owner: self(),
      connection: STT.connection_options(config),
      transport_options: options
    ]

    spec = %{
      id: module,
      start: {module, :start_link, [args]},
      restart: :temporary,
      shutdown: :brutal_kill
    }

    case DynamicSupervisor.start_child(state.sockets, spec) do
      {:ok, wire} ->
        Process.monitor(wire)
        settings = config |> STT.session_settings() |> Map.delete("turn_detection")
        timer = Process.send_after(self(), {:setup_timeout, wire}, 5_000)

        %{
          state
          | wire: wire,
            module: module,
            settings: settings,
            timer: timer,
            identity: config.speech_ref,
            phase: :opening
        }

      _ ->
        state
    end
  end

  @impl true
  def handle_call({:attach, config, module, options, allowed?}, {pid, _}, state) do
    # A previous flush may have failed while this reply waited for admission.
    # Start a new wire for its own authorized audio only. Never replay a range.
    state =
      if state.phase == :idle and allowed?.(),
        do: open(state, config, module, options),
        else: state

    if is_nil(state.lease) and allowed?.() and state.identity == config.speech_ref and
         state.phase in [:opening, :configuring, :ready] do
      state = %{state | lease: {pid, Process.monitor(pid)}, allowed?: allowed?}
      if state.phase == :ready, do: notify(state, :ready)
      {:reply, :ok, state}
    else
      {:reply, {:error, :session_failed}, state}
    end
  end

  def handle_call({:audio, pcm}, {pid, _}, %{lease: {pid, _}} = state),
    do: command(state, :send_audio, [pcm], :sending)

  def handle_call(:flush, {pid, _}, %{lease: {pid, _}} = state),
    do: command(state, :flush, [], :flushing)

  def handle_call(_, _, state), do: {:reply, {:error, :session_failed}, state}

  @doc false
  def accepts?(phase, :send_audio), do: phase in [:ready, :sending]
  def accepts?(phase, :flush), do: phase == :sending
  def accepts?(phase, :delta), do: phase in [:sending, :flushing]
  def accepts?(phase, :flushed), do: phase == :flushing

  defp command(state, operation, args, phase) do
    with true <- accepts?(state.phase, operation),
         true <- state.allowed?.(),
         true <- function_exported?(state.module, operation, length(args) + 2),
         :ok <- call(state, operation, args ++ [state.allowed?]) do
      {:reply, :ok, %{state | phase: phase}}
    else
      _ -> {:reply, {:error, :session_failed}, retire(state)}
    end
  end

  @impl true
  def handle_info({:vxpipe_stt_transport, wire, {:message, payload}}, %{wire: wire} = state) do
    with true <- is_binary(payload) and byte_size(payload) <= 262_144,
         {:ok, packet} <- JSON.decode(payload),
         {:ok, next} <- advance(state, packet) do
      {:noreply, next}
    else
      _ -> {:noreply, retire(state)}
    end
  end

  def handle_info({:vxpipe_stt_transport, wire, _}, %{wire: wire} = state),
    do: {:noreply, retire(state)}

  def handle_info({:setup_timeout, wire}, %{wire: wire, timer: timer} = state)
      when is_reference(timer),
      do: {:noreply, retire(state)}

  def handle_info({:DOWN, _, :process, wire, _}, %{wire: wire} = state),
    do: {:noreply, retire(state)}

  def handle_info({:DOWN, ref, :process, pid, _}, %{lease: {pid, ref}} = state),
    do: {:noreply, retire(state)}

  def handle_info(_, state), do: {:noreply, state}

  defp advance(%{phase: :opening} = state, %{"type" => "session.created", "session" => session})
       when is_map(session) do
    with :ok <- call(state, :configure, [state.settings]),
         do: {:ok, %{state | phase: :configuring}}
  end

  defp advance(%{phase: :configuring} = state, %{
         "type" => "session.updated",
         "session" => settings
       })
       when is_map(settings) do
    with true <- Map.take(settings, Map.keys(state.settings)) == state.settings,
         true <-
           is_nil(settings["turn_detection"]) and
             settings["language"] == state.settings["language"] do
      Process.cancel_timer(state.timer)
      notify(state, :ready)
      {:ok, %{state | phase: :ready, timer: nil}}
    end
  end

  defp advance(state, %{"type" => "transcription.text.delta", "text" => text})
       when is_binary(text) do
    if accepts?(state.phase, :delta) do
      notify(state, {:delta, text})
      {:ok, state}
    end
  end

  defp advance(%{lease: {_, ref}} = state, %{"type" => "transcription.flush_done"}) do
    if accepts?(state.phase, :flushed) do
      Process.demonitor(ref, [:flush])
      notify(state, :flushed)
      {:ok, %{state | phase: :ready, lease: nil, allowed?: nil}}
    end
  end

  defp advance(_, _), do: :error

  defp call(state, operation, args) do
    apply(state.module, operation, [state.wire | args])
  catch
    :exit, _ -> :error
  end

  defp retire(%{wire: nil} = state), do: state

  defp retire(state) do
    if state.timer, do: Process.cancel_timer(state.timer)

    if state.lease do
      {_pid, ref} = state.lease
      Process.demonitor(ref, [:flush])
      notify(state, :failed)
    end

    DynamicSupervisor.terminate_child(state.sockets, state.wire)
    %__MODULE__{sockets: state.sockets}
  end

  defp notify(%{lease: nil}, _), do: :ok
  defp notify(%{lease: {pid, _}}, event), do: send(pid, {:mistral_agent, self(), event})

  @impl true
  def format_status(status) do
    status
    |> Map.put(:state, :agent_stream)
    |> Map.put(:message, :redacted)
    |> Map.put(:reason, :redacted)
    |> Map.put(:log, [])
  end
end
