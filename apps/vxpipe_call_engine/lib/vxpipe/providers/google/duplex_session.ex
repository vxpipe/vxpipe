defmodule Vxpipe.Providers.Google.DuplexSession do
  @moduledoc "One Gemini Live Duplex interaction and its bounded WebSocket legs."
  use GenServer
  @behaviour Vxpipe.CallEngine.Speech.STSProvider
  alias Vxpipe.CallEngine.Speech.{Channel, Descriptor, Event, SessionTree, STSProvider}
  alias Vxpipe.CallEngine.Speech.Duplex.Output
  alias Vxpipe.Providers.Google.{Duplex, DuplexMedia, DuplexSocket, LiveInteractions, STS}

  @impl true
  defdelegate models(), to: Duplex

  @impl true
  def configure(options) do
    with {:ok, public} <- Duplex.public_options(options) do
      Descriptor.new(
        kind: :sts,
        settings: public,
        input_format: STS.pcm_format(16_000),
        format: STS.pcm_format(24_000),
        usage_identity: %{provider: :google, model: public.model, provenance: :locally_measured},
        readiness: :provider_acknowledged,
        endpointing: :provider_semantic,
        speech_start?: true,
        turn_control: "provider",
        turn_control_supported: ["provider"],
        response_start?: true,
        input_transcript?: true,
        output_transcript?: true,
        output_settlement: :transcript_end,
        history_reconciliation?: false,
        output_shape: :continuous,
        barge_in: :provider,
        continuity: :resumption_handle,
        tool_cancellation?: false,
        hold: :mute
      )
    end
  end

  @impl true
  def start_link(opts), do: STSProvider.start_link(__MODULE__, opts)
  @impl true
  def push_audio(_, _), do: {:error, :unsupported_operation}
  @impl true
  def push_text(_, _, _), do: {:error, :unsupported_operation}
  @impl true
  def input_activity(_, _), do: {:error, :unsupported_operation}
  @impl true
  def submit_input(pid, context, op), do: GenServer.call(pid, {:input, context, op}, 5000)
  @impl true
  def interrupt(pid, turn), do: GenServer.call(pid, {:interrupt, turn}, 2000)
  @impl true
  def set_input_hold(pid, value), do: GenServer.cast(pid, {:hold, value})
  @impl true
  def finish_usage(pid) do
    GenServer.call(pid, :finish_usage, 750)
  catch
    :exit, _ -> nil
  end

  @impl true
  def close(pid) do
    GenServer.call(pid, :close, 5000)
  catch
    :exit, _ -> :ok
  end

  @impl true
  def init(options) do
    channel = GenServer.whereis(Keyword.fetch!(options, :channel))
    private = Keyword.fetch!(options, :private)
    descriptor = Keyword.fetch!(options, :descriptor)
    config = Keyword.fetch!(private, :config)

    with :ok <- Duplex.validate(config),
         {:ok, ^descriptor} <-
           configure(model: config.model, voice: config.voice, language: config.language),
         :ok <- Channel.bind(channel) do
      state = %{
        channel: channel,
        config: config,
        supervisor: SessionTree.providers(Keyword.fetch!(options, :allocation)),
        transport: Keyword.get(private, :wire_module, DuplexSocket),
        options: Keyword.get(private, :wire_options, []),
        wire: nil,
        phase: :connecting,
        interaction: nil,
        rotating?: false,
        tick: nil,
        duration_ms: 0,
        finishing: nil,
        media: DuplexMedia.new(channel, config.opening),
        calls: %{},
        seen: MapSet.new()
      }

      {:ok, state, {:continue, :connect}}
    else
      _ -> {:stop, :initialization_failed}
    end
  end

  @impl true
  def handle_continue(:connect, state) do
    opts = [
      owner: self(),
      connection: state.config,
      transport_options: state.options,
      deferred: true
    ]

    spec = %{
      id: state.transport,
      start: {state.transport, :start_link, [opts]},
      restart: :temporary,
      shutdown: 1500
    }

    case DynamicSupervisor.start_child(state.supervisor, spec) do
      {:ok, pid} ->
        Process.monitor(pid)
        Process.send_after(self(), {:setup_timeout, pid}, 15_000)
        {:noreply, %{state | wire: pid, phase: :connecting, rotating?: false}}

      _ ->
        stop(state)
    end
  end

  @impl true
  def handle_call(:finish_usage, {caller, _} = from, %{phase: :ready} = state) do
    with ^caller <- Channel.input_consumer(state.channel),
         :ok <- write(state, LiveInteractions.complete()) do
      Process.send_after(self(), :completion_timeout, 550)

      {:noreply,
       %{state | phase: :finishing, rotating?: false, finishing: {from, state.duration_ms}}}
    else
      _ -> {:reply, nil, state}
    end
  end

  def handle_call(:finish_usage, _, state), do: {:reply, nil, state}

  def handle_call(:close, _, state) do
    if state.wire do
      if state.phase == :ready, do: write(state, LiveInteractions.complete())
      state.transport.close(state.wire)
    end

    {:stop, :normal, :ok, state}
  end

  def handle_call({:input, _, _}, _, %{phase: phase} = state) when phase != :ready,
    do: {:reply, {:error, :busy}, state}

  def handle_call({:input, context, {:audio, pcm}}, _, state),
    do: respond(state, DuplexMedia.input(state.media, context, pcm))

  def handle_call({:input, context, {:opening, _, opening}}, _, state),
    do: respond(state, DuplexMedia.opening(state.media, context, opening))

  def handle_call({:input, context, {:tool_result, ref, result}}, _, state) do
    case Map.fetch(state.calls, ref) do
      {:ok, {id, name}} ->
        with {:ok, encoded} <- LiveInteractions.result(id, name, result),
             :ok <- write(state, encoded) do
          media = Output.result_context(state.media, context)
          {:reply, :ok, %{state | calls: Map.delete(state.calls, ref), media: media}}
        else
          {:error, :invalid_tool_result} = error -> {:reply, error, state}
          _ -> fail_call(state)
        end

      :error ->
        {:reply, {:error, :stale_request}, state}
    end
  end

  def handle_call({:interrupt, ref}, _, state),
    do: respond(state, Output.interrupt(state.media, ref))

  def handle_call(_, _, state), do: {:reply, {:error, :unsupported_operation}, state}

  defp respond(state, {:ok, media}), do: {:reply, :ok, %{state | media: media}}

  defp respond(state, {:error, reason} = error)
       when reason in [:busy, :unsupported_operation, :stale_request], do: {:reply, error, state}

  defp respond(state, _), do: fail_call(state)

  @impl true
  def handle_cast({:hold, held}, state) do
    {:noreply, %{state | media: DuplexMedia.hold(state.media, held)}}
  end

  @impl true
  def handle_info({:vxpipe_socket_connected, wire}, %{wire: wire, phase: :connecting} = state) do
    case write(state, LiveInteractions.start(state.config, state.interaction)) do
      :ok -> {:noreply, %{state | phase: :negotiating}}
      _ -> stop(state)
    end
  end

  def handle_info({:vxpipe_sts_transport, wire, {:message, packet}}, %{wire: wire} = state),
    do: packet(state, LiveInteractions.decode(packet), nil)

  def handle_info({:vxpipe_sts_transport, wire, {:decoded, packet, ack}}, %{wire: wire} = state),
    do: packet(state, packet, ack)

  def handle_info({:vxpipe_sts_transport, wire, {:closed, reason}}, %{wire: wire} = state) do
    if state.phase == :ready and Duplex.reattach?(state.rotating?, reason == :peer_closed),
      do: {:noreply, %{state | wire: nil, phase: :connecting}, {:continue, :connect}},
      else: disconnected(state)
  end

  def handle_info({:DOWN, _, :process, wire, _}, %{wire: wire} = state), do: disconnected(state)

  def handle_info({:setup_timeout, wire}, %{wire: wire, phase: phase} = state)
      when phase in [:connecting, :negotiating], do: stop(state)

  def handle_info({:rotate_timeout, wire}, %{wire: wire, rotating?: true} = state),
    do: stop(state)

  def handle_info({:audio_tick, wire}, %{wire: wire, phase: :ready} = state) do
    {pcm, media} = DuplexMedia.next(state.media)

    case write(state, LiveInteractions.audio(pcm)) do
      :ok -> {:noreply, schedule(%{state | media: media}, DuplexMedia.input_ms(byte_size(pcm)))}
      _ when state.rotating? -> {:noreply, state}
      _ -> stop(state)
    end
  end

  def handle_info({:vxpipe_speech_output, channel, turn, output}, %{channel: channel} = state),
    do: media(state, Output.admitted(state.media, turn, output))

  def handle_info({:vxpipe_speech_response_discard, channel, turn}, %{channel: channel} = state),
    do: media(state, DuplexMedia.discarded(state.media, turn))

  def handle_info(
        {:vxpipe_speech_credit, channel, output, credit, :ok},
        %{channel: channel} = state
      ),
      do: {:noreply, %{state | media: Output.credit(state.media, output, credit)}}

  def handle_info({:vxpipe_speech_credit, channel, _, _, _}, %{channel: channel} = state),
    do: stop(state)

  def handle_info({:output_idle, generation}, %{media: %{output_generation: generation}} = state),
    do: media(state, DuplexMedia.idle(%{state.media | output_timer: nil}))

  def handle_info(
        {:opening_deadline, deadline},
        %{media: %{fixed_opening: %{deadline: deadline}}} = state
      ),
      do: stop(state)

  def handle_info(:completion_timeout, %{phase: :finishing} = state),
    do: {:noreply, finish(state)}

  def handle_info(:interaction_ended, state), do: stop(state)

  def handle_info(_, state), do: {:noreply, state}

  defp media(state, {:ok, next}), do: {:noreply, %{state | media: next}}
  defp media(state, _), do: stop(state)

  defp packet(state, payload, ack) do
    with {:ok, event} <- payload,
         {:ok, next} <- apply_event(state, event) do
      if ack, do: send(state.wire, {:vxpipe_tts_audio_result, self(), ack, :ok})
      {:noreply, next}
    else
      _ -> stop(state)
    end
  end

  defp apply_event(%{phase: :negotiating, interaction: nil} = state, {:created, id}) do
    with :ok <- Event.emit(state.channel, :ready, readiness: :provider_acknowledged),
         do: {:ok, ready(%{state | interaction: id})}
  end

  defp apply_event(%{phase: :negotiating, interaction: id} = state, :attached) when is_binary(id),
    do: {:ok, ready(state)}

  defp apply_event(%{phase: :finishing} = state, {kind, usage})
       when kind in [:completed, :status] do
    {from, total} = state.finishing
    next = %{state | finishing: {from, max(total, duration(usage))}}
    if kind == :completed, do: {:ok, finish(next)}, else: {:ok, next}
  end

  defp apply_event(%{phase: phase} = state, _) when phase in [:finishing, :ended],
    do: {:ok, state}

  defp apply_event(%{phase: :ready} = state, :rotate) do
    if not state.rotating?, do: Process.send_after(self(), {:rotate_timeout, state.wire}, 30_000)
    {:ok, %{state | rotating?: true}}
  end

  defp apply_event(%{phase: :ready} = state, {kind, _} = event)
       when kind in [:audio, :transcript] do
    with {:ok, next} <- DuplexMedia.accept(state.media, event), do: {:ok, %{state | media: next}}
  end

  defp apply_event(%{phase: :ready} = state, {:call, id, name, args}) do
    cond do
      MapSet.member?(state.seen, id) -> {:ok, state}
      map_size(state.calls) >= 16 or MapSet.size(state.seen) >= 4096 -> {:error, :tool_limit}
      not Enum.any?(state.config.tools, &(&1["name"] == name)) -> {:error, :unknown_tool}
      true -> tool(state, id, name, args)
    end
  end

  defp apply_event(%{phase: :ready} = state, {:status, usage}), do: report(state, usage)

  defp apply_event(%{phase: :ready} = state, {:completed, usage}) do
    with {:ok, next} <- report(state, usage) do
      send(self(), :interaction_ended)
      {:ok, %{next | phase: :ended}}
    end
  end

  defp apply_event(state, :ignore), do: {:ok, state}
  defp apply_event(_, _), do: {:error, :unexpected_event}

  defp disconnected(%{phase: :finishing} = state), do: {:noreply, finish(%{state | wire: nil})}
  defp disconnected(%{phase: :ended} = state), do: {:noreply, %{state | wire: nil}}
  defp disconnected(state), do: stop(state)

  defp finish(%{finishing: {from, ms}} = state) do
    report = if ms > state.duration_ms, do: %{kind: :voice, milliseconds: ms - state.duration_ms}
    GenServer.reply(from, report)
    %{state | phase: :ended, finishing: nil, duration_ms: ms}
  end

  defp duration(%{"total_audio_seconds" => seconds})
       when is_number(seconds) and seconds >= 0 and seconds <= 86_400, do: round(seconds * 1000)

  defp duration(_), do: 0

  defp report(state, usage) do
    ms = duration(usage)

    if ms > state.duration_ms do
      with :ok <-
             Event.emit(state.channel, :provider_usage,
               usage: %{kind: :voice, milliseconds: ms - state.duration_ms}
             ),
           do: {:ok, %{state | duration_ms: ms}}
    else
      {:ok, state}
    end
  end

  defp tool(state, id, name, args) do
    ref = make_ref()

    with %{held?: false, fixed_opening: nil, opening: nil} <- state.media,
         context when is_reference(context) <- Output.origin(state.media),
         :ok <-
           Event.emit(state.channel, :tool_call,
             call_ref: ref,
             turn_ref: make_ref(),
             tool_name: name,
             arguments: args,
             response_context: context
           ) do
      {:ok,
       %{state | calls: Map.put(state.calls, ref, {id, name}), seen: MapSet.put(state.seen, id)}}
    else
      _ -> {:error, :unavailable_tool}
    end
  end

  defp ready(state),
    do: schedule(%{state | phase: :ready, tick: System.monotonic_time(:millisecond)}, 20)

  defp schedule(state, delay_ms) do
    now = System.monotonic_time(:millisecond)
    tick = max(state.tick + delay_ms, now + 1)
    Process.send_after(self(), {:audio_tick, state.wire}, tick - now)
    %{state | tick: tick}
  end

  defp write(state, data), do: state.transport.send_control(state.wire, data)
  defp stop(state), do: {:stop, {:shutdown, :session_failed}, state}

  defp fail_call(state),
    do: {:stop, {:shutdown, :session_failed}, {:error, :session_failed}, state}

  @impl true
  def format_status(status),
    do: Map.merge(status, %{state: :duplex, message: :redacted, reason: :redacted, log: []})
end
