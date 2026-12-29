defmodule Vxpipe.Providers.FishAudio.LiveSession do
  @moduledoc "Live 3 speech with provider turns and host-authored replies."
  use GenServer
  @behaviour Vxpipe.CallEngine.Speech.STSProvider
  alias Vxpipe.CallEngine.Speech.{Channel, Descriptor, Event, SessionTree, STSProvider}
  alias Vxpipe.Providers.FishAudio.{LiveOutput, LiveSocket, LiveTurns, Protocol}
  @silence :binary.copy(<<0, 0>>, 320)

  alias Vxpipe.Providers.FishAudio.Live

  @impl true
  defdelegate models(), to: Live

  @impl true
  def configure(options) do
    with {:ok, settings} <- Live.public_options(options) do
      pcm = Vxpipe.CallEngine.Speech.Realtime.Protocol.pcm_format()

      Descriptor.new(
        kind: :sts,
        settings: settings,
        input_format: %{pcm | sample_rate: 16_000},
        format: pcm,
        usage_identity: %{
          provider: :fish_audio,
          model: settings.model,
          provenance: :locally_measured
        },
        readiness: :provider_acknowledged,
        endpointing: :provider_semantic,
        speech_start?: true,
        turn_control: "provider",
        turn_control_supported: ["provider"],
        input_transcript?: true,
        output_transcript?: true,
        response_start?: true,
        llm_reply?: true,
        output_timing: :receipt,
        output_settlement: :generation_boundary,
        history_reconciliation?: false,
        output_shape: :continuous,
        barge_in: :provider,
        continuity: :none,
        tool_cancellation?: false,
        hold: :mute
      )
    end
  end

  @impl true
  def start_link(options), do: STSProvider.start_link(__MODULE__, options)
  @impl true
  def submit_input(pid, context, command),
    do: GenServer.call(pid, {:input, context, command}, 5000)

  @impl true
  def push_audio(_, _), do: {:error, :unsupported_operation}
  @impl true
  def push_text(_, _, _), do: {:error, :unsupported_operation}
  @impl true
  def input_activity(_, _), do: {:error, :unsupported_operation}
  @impl true
  def interrupt(pid, turn), do: GenServer.call(pid, {:interrupt, turn}, 2000)
  @impl true
  # The channel orders these commands and gates caller input immediately.
  # Waiting on a call here would block the very channel receiving turn evidence.
  def set_input_hold(pid, value), do: GenServer.cast(pid, {:hold, value})
  @impl true
  def close(pid) do
    GenServer.call(pid, :close, 2000)
  catch
    :exit, _ -> :ok
  end

  @impl true
  def init(options) do
    channel = GenServer.whereis(Keyword.fetch!(options, :channel))
    private = Keyword.fetch!(options, :private)
    config = Keyword.fetch!(private, :config)
    descriptor = Keyword.fetch!(options, :descriptor)

    with %Live{} <- config,
         {:ok, ^config} <- Live.new(Map.to_list(Map.from_struct(config))),
         {:ok, ^descriptor} <-
           configure(model: config.model, voice: config.voice, language: config.language),
         :ok <- Channel.bind(channel) do
      {:ok,
       %{
         channel: channel,
         config: config,
         supervisor: SessionTree.providers(Keyword.fetch!(options, :allocation)),
         wire_module: Keyword.get(private, :wire_module, LiveSocket),
         wire_options: Keyword.get(private, :wire_options, []),
         wire: nil,
         limits: nil,
         seq: -1,
         index: 0,
         turns: LiveTurns.new(),
         reply: nil,
         retired: MapSet.new(),
         input: <<>>,
         held?: false,
         next_tick: nil,
         ending?: false,
         last_packet: nil
       }, {:continue, :connect}}
    else
      _ -> {:stop, :initialization_failed}
    end
  end

  @impl true
  def handle_continue(:connect, state) do
    opts = [
      owner: self(),
      connection: Live.connection(state.config),
      transport_options: state.wire_options
    ]

    spec = %{
      id: state.wire_module,
      start: {state.wire_module, :start_link, [opts]},
      restart: :temporary,
      shutdown: :brutal_kill
    }

    case DynamicSupervisor.start_child(state.supervisor, spec) do
      {:ok, wire} ->
        Process.monitor(wire)
        Process.send_after(self(), :setup_timeout, 15_000)
        {:noreply, %{state | wire: wire}}

      _ ->
        stop(state)
    end
  end

  def handle_continue(:pause, state) do
    case LiveTurns.pause(state) do
      {:ok, next} -> {:noreply, next}
      _ -> stop(state)
    end
  end

  @impl true
  def handle_call(:close, _, state) do
    if state.wire, do: state.wire_module.close(state.wire)
    {:stop, :normal, :ok, state}
  end

  def handle_call(_, _, %{limits: nil} = state), do: {:reply, {:error, :busy}, state}

  def handle_call({:input, _, {:audio, pcm}}, _, state)
      when is_binary(pcm) and rem(byte_size(pcm), 2) == 0 and byte_size(pcm) > 0 do
    cond do
      state.held? -> {:reply, :ok, state}
      byte_size(pcm) + byte_size(state.input) > 32_000 -> {:reply, {:error, :busy}, state}
      true -> {:reply, :ok, %{state | input: state.input <> pcm}}
    end
  end

  def handle_call({:input, context, {:llm_reply, action}}, _, state) when is_reference(context) do
    case LiveOutput.command(state, context, action) do
      {:ok, state} -> {:reply, :ok, state}
      {:error, reason} when reason in [:busy, :stale_request] -> {:reply, {:error, reason}, state}
      _ -> stop_reply(state)
    end
  end

  def handle_call({:interrupt, turn}, _, state) do
    case LiveOutput.cancel(state, turn) do
      {:ok, state} -> {:reply, :ok, state}
      _ -> stop_reply(state)
    end
  end

  def handle_call(_, _, state), do: {:reply, {:error, :unsupported_operation}, state}

  @impl true
  def handle_cast({:hold, value}, state) when is_boolean(value) do
    type = if value, do: "listen.pause", else: "listen.resume"

    case write(state, Protocol.frame(%{type: type})) do
      :ok when value -> {:noreply, %{state | held?: true, input: <<>>}, {:continue, :pause}}
      :ok -> {:noreply, %{state | held?: false, input: <<>>}}
      _ -> stop(state)
    end
  end

  @impl true
  def handle_info({:vxpipe_socket_connected, wire}, %{wire: wire} = state) do
    case write(state, Live.start(state.config)) do
      :ok -> {:noreply, state}
      _ -> stop(state)
    end
  end

  def handle_info({:vxpipe_fish_live, wire, ack, frame}, %{wire: wire} = state) do
    with {:ok, packet} <- Protocol.decode(frame),
         {:ok, state} <- packet(state, packet),
         {:ok, state} <- LiveOutput.drain(state),
         false <- state.ending? and is_nil(state.reply) do
      if ack, do: send(wire, {:vxpipe_tts_audio_result, self(), ack, :ok})
      {:noreply, state}
    else
      _ -> stop(state)
    end
  end

  def handle_info({:reply_timeout, ref, phase}, %{reply: %{ref: ref, deadline: phase}} = state),
    do: stop(state)

  def handle_info(:audio_tick, state) do
    {pcm, rest} =
      case state.input do
        <<pcm::binary-size(640), rest::binary>> -> {pcm, rest}
        short -> {short <> binary_part(@silence, 0, 640 - byte_size(short)), <<>>}
      end

    now = System.monotonic_time(:millisecond)

    with true <- now - state.last_packet < 1000 * state.limits.idle,
         :ok <- write(state, Protocol.audio(pcm)) do
      next_tick = max(state.next_tick + 20, now + 1)
      Process.send_after(self(), :audio_tick, next_tick - now)
      {:noreply, %{state | next_tick: next_tick, input: rest}}
    else
      _ -> stop(state)
    end
  end

  def handle_info(
        {:vxpipe_speech_output, channel, turn, output},
        %{channel: channel, reply: %{ref: turn, output: nil} = reply} = state
      ),
      do: drain(%{state | reply: %{reply | output: output}})

  def handle_info(
        {:vxpipe_speech_credit, channel, output, credit, :ok},
        %{channel: channel, reply: %{output: output, credit: credit} = reply} = state
      ),
      do: drain(%{state | reply: %{reply | credit: nil}})

  def handle_info({:vxpipe_speech_credit, channel, _, _, _}, %{channel: channel} = state),
    do: stop(state)

  def handle_info(
        {:vxpipe_speech_output_settled, channel, turn, output, _},
        %{channel: channel, reply: %{output: output, ref: turn, completed?: true}} = state
      ) do
    {:ok, state} = LiveOutput.retire(state)
    if state.ending?, do: stop(state), else: {:noreply, state}
  end

  def handle_info({:vxpipe_fish_closed, wire}, %{wire: wire} = state), do: stop(state)
  def handle_info({:DOWN, _, :process, wire, _}, %{wire: wire} = state), do: stop(state)
  def handle_info(:setup_timeout, %{limits: nil} = state), do: stop(state)
  def handle_info(:duration_limit, state), do: stop(state)
  def handle_info(_, state), do: {:noreply, state}

  defp packet(state, %{"seq" => seq} = message) when is_integer(seq) and seq > state.seq do
    state = %{state | seq: seq, last_packet: System.monotonic_time(:millisecond)}
    dispatch(state, message)
  end

  defp packet(state, %{"seq" => seq}) when is_integer(seq) and seq <= state.seq, do: {:ok, state}
  defp packet(_, _), do: {:error, :invalid_message}

  defp dispatch(%{limits: nil} = state, message) do
    with {:ok, limits} <- Live.negotiate(message),
         :ok <- Event.emit(state.channel, :ready, readiness: :provider_acknowledged) do
      Process.send_after(self(), :duration_limit, limits.duration * 1000)
      Process.send_after(self(), :audio_tick, 20)
      {:ok, %{state | limits: limits, next_tick: state.last_packet + 20}}
    end
  end

  defp dispatch(state, %{"type" => "audio", "data" => %Msgpax.Bin{data: pcm}})
       when is_binary(pcm) and byte_size(pcm) in 2..131_072 and rem(byte_size(pcm), 2) == 0,
       do: LiveOutput.audio(state, pcm)

  defp dispatch(state, %{"type" => "turn." <> _} = message),
    do: LiveTurns.apply_event(state, message)

  defp dispatch(state, %{"type" => "reply." <> _} = message),
    do: LiveOutput.packet(state, message)

  defp dispatch(state, %{"type" => "session.ending"}) do
    if state.reply, do: {:ok, %{state | ending?: true}}, else: {:error, :session_ending}
  end

  defp dispatch(_, %{"type" => type})
       when type in ["audio", "session.started", "error", "session.ended"],
       do: {:error, :session_failed}

  defp dispatch(state, _), do: {:ok, state}

  defp drain(state) do
    case LiveOutput.drain(state) do
      {:ok, state} -> {:noreply, state}
      _ -> stop(state)
    end
  end

  defp write(state, frame), do: state.wire_module.write(state.wire, frame)
  defp stop(state), do: {:stop, {:shutdown, :session_failed}, state}

  defp stop_reply(state),
    do: {:stop, {:shutdown, :session_failed}, {:error, :session_failed}, state}

  @impl true
  def format_status(status),
    do: Map.merge(status, %{state: :fish_live, reason: :redacted, message: :redacted, log: []})
end
