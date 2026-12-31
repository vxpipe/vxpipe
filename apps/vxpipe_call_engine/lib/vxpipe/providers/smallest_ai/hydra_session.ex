defmodule Vxpipe.Providers.SmallestAI.HydraSession do
  @moduledoc "Hydra duplex session. Each response keeps its original engine input context until playback settles."
  use GenServer
  @behaviour Vxpipe.CallEngine.Speech.STSProvider
  alias Vxpipe.CallEngine.Speech.{Channel, Event, SessionTree, STSProvider, TwoWay}
  alias Vxpipe.Providers.SmallestAI.{Hydra, HydraOutput, HydraSocket}

  @impl true
  defdelegate models(), to: Hydra

  defdelegate offerings(), to: Hydra

  def profile do
    %TwoWay.Profile{
      protocol: Hydra,
      input_rate: 16_000,
      output_rate: 16_000,
      reasoning: :native,
      input_transcript?: false,
      output_transcript?: false,
      controls: ["provider"],
      timing: :untimed_final,
      settlement: :generation_boundary,
      shape: :continuous,
      barge_in: :provider,
      continuity: :none,
      tool_cancellation?: false,
      hold: :mute,
      provenance: :locally_measured,
      private_notices?: false
    }
  end

  @impl true
  def configure(options) do
    with {:ok, offer} <- Hydra.offering(options), do: TwoWay.configure(offer, options)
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
  def set_input_hold(pid, value), do: GenServer.call(pid, {:hold, value}, 2000)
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

    with :ok <- Hydra.validate(config),
         {:ok, ^descriptor} <- configure(Hydra.settings(config)),
         :ok <- Channel.bind(channel) do
      {:ok,
       %{
         channel: channel,
         config: config,
         supervisor: SessionTree.providers(Keyword.fetch!(options, :allocation)),
         wire_module: Keyword.get(private, :wire_module, HydraSocket),
         wire_options: Keyword.get(private, :wire_options, []),
         wire: nil,
         stage: :created,
         context: nil,
         caller: nil,
         pending: nil,
         index: 0,
         reply: nil,
         retired: MapSet.new(),
         held?: false,
         cancelling: nil,
         generation_timer: nil,
         queued: nil,
         retired_calls: MapSet.new()
       }, {:continue, :connect}}
    else
      _ -> {:stop, :initialization_failed}
    end
  end

  @impl true
  def handle_continue(:connect, state) do
    opts = [
      owner: self(),
      connection: Hydra.connection(state.config),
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

  @impl true
  def handle_call(:close, _, state), do: {:stop, :normal, :ok, state}

  def handle_call({:input, _, _}, _, %{stage: stage} = state) when stage != :ready,
    do: {:reply, {:error, :busy}, state}

  # A continuous ingress may keep its clock running during hold. Consume
  # these frames locally without feeding samples or origins to Hydra.
  def handle_call({:input, _, {:audio, _}}, _, %{held?: true} = state), do: {:reply, :ok, state}

  def handle_call({:input, context, {:audio, pcm}}, _, %{held?: false} = state)
      when is_reference(context) and is_binary(pcm) and rem(byte_size(pcm), 2) == 0 do
    case write(state, %{type: "input_audio_buffer.append", audio: Base.encode64(pcm)}) do
      :ok -> {:reply, :ok, %{state | context: context}}
      _ -> stop_reply(state)
    end
  end

  def handle_call({:input, _, {:tool_result, ref, result}}, _, state) do
    case HydraOutput.tool_result(state, ref, result) do
      {:ok, next} -> {:reply, :ok, watch_generation(next)}
      _ -> stop_reply(state)
    end
  end

  def handle_call({:interrupt, turn}, _, %{reply: %{ref: turn}} = state) do
    with {:ok, next} <- HydraOutput.cut(state, :local),
         {:ok, final} <- HydraOutput.drain(next) do
      {:reply, :ok, watch_generation(final)}
    else
      _ -> stop_reply(state)
    end
  end

  def handle_call({:interrupt, _}, _, state), do: {:reply, :ok, state}

  def handle_call({:hold, true}, _, state) do
    {:reply, :ok,
     watch_generation(%{state | held?: true, context: nil, pending: nil, caller: nil})}
  end

  def handle_call({:hold, false}, _, state) do
    case HydraOutput.resume(state) do
      {:ok, next} -> {:reply, :ok, watch_generation(next)}
      _ -> stop_reply(state)
    end
  end

  def handle_call(_, _, state), do: {:reply, {:error, :unsupported_operation}, state}

  @impl true
  def handle_info({:hydra_frame, wire, ack, {:text, json}}, %{wire: wire} = state)
      when byte_size(json) <= 524_288 do
    with {:ok, %{"type" => type} = packet} <- JSON.decode(json),
         {:ok, next} <- receive_packet(state, type, packet),
         {:ok, final} <- HydraOutput.drain(next) do
      if ack, do: send(wire, {:vxpipe_tts_audio_result, self(), ack, :ok})
      {:noreply, final}
    else
      _ -> stop(state)
    end
  end

  def handle_info({:hydra_frame, wire, _, _}, %{wire: wire} = state), do: stop(state)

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

  def handle_info(
        {:vxpipe_speech_credit, channel, output, credit, _},
        %{channel: channel, reply: %{output: output, credit: credit}} = state
      ),
      do: stop(state)

  def handle_info(
        {:vxpipe_speech_output_settled, channel, turn, output, _},
        %{channel: channel, reply: %{output: output, ref: turn, completed?: true}} = state
      ),
      do: drain(HydraOutput.retire(state))

  def handle_info(
        {:vxpipe_speech_response_discard, channel, turn},
        %{channel: channel, reply: %{ref: turn, output: nil}} = state
      ) do
    case HydraOutput.cut(state, :discard) do
      {:ok, next} -> drain(watch_generation(next))
      _ -> stop(state)
    end
  end

  def handle_info({:hydra_closed, wire}, %{wire: wire} = state), do: stop(state)
  def handle_info({:DOWN, _, :process, wire, _}, %{wire: wire} = state), do: stop(state)
  def handle_info({:cancel_timeout, id}, %{cancelling: id} = state), do: stop(state)

  def handle_info({:timeout, timer, :generation}, %{generation_timer: timer} = state)
      when is_reference(timer), do: stop(state)

  def handle_info(:setup_timeout, %{stage: stage} = state) when stage != :ready, do: stop(state)
  def handle_info(_, state), do: {:noreply, state}

  defp receive_packet(_, "error", _), do: :error

  defp receive_packet(%{stage: :created} = state, "session.created", _) do
    with :ok <- write(state, Hydra.setup(state.config)), do: {:ok, %{state | stage: :configured}}
  end

  defp receive_packet(%{stage: :configured} = state, "session.configured", %{"session" => session}) do
    with true <- Hydra.accepted?(session, state.config),
         :ok <- Event.emit(state.channel, :ready, readiness: :provider_acknowledged),
         do: {:ok, %{state | stage: :ready}}
  end

  defp receive_packet(%{stage: stage}, _, _) when stage != :ready, do: :error

  defp receive_packet(%{held?: true} = state, "input_audio_buffer." <> _, _), do: {:ok, state}

  defp receive_packet(
         %{caller: nil, context: context} = state,
         "input_audio_buffer.speech_started",
         _
       )
       when is_reference(context) do
    turn = make_ref()

    with :ok <- Event.emit(state.channel, :speech_started, turn_ref: turn),
         do: {:ok, %{state | caller: {turn, context}}}
  end

  defp receive_packet(%{caller: {turn, context}} = state, "input_audio_buffer.speech_stopped", _) do
    with :ok <-
           Event.emit(state.channel, :turn_ended,
             turn_ref: turn,
             text: "",
             endpointing: :provider_semantic
           ),
         do: {:ok, %{state | caller: nil, pending: context}}
  end

  defp receive_packet(state, "response." <> type, packet) do
    case HydraOutput.receive_packet(state, type, packet) do
      {:ok, next} when next != state -> {:ok, watch_generation(next)}
      result -> result
    end
  end

  defp receive_packet(state, _, _), do: {:ok, state}

  # Only the newest response can be generating. Its idle timeout excludes
  # tool execution, muted input and local playout after the terminal frame.
  defp watch_generation(state) do
    if state.generation_timer, do: Process.cancel_timer(state.generation_timer)

    timer =
      case state.queued || state.reply do
        %{done?: false, calls: calls} when not state.held? and map_size(calls) == 0 ->
          :erlang.start_timer(60_000, self(), :generation)

        _ ->
          nil
      end

    %{state | generation_timer: timer}
  end

  defp drain(state) do
    case HydraOutput.drain(state) do
      {:ok, state} -> {:noreply, state}
      _ -> stop(state)
    end
  end

  defp write(state, packet), do: HydraOutput.write(state, packet)
  defp stop(state), do: {:stop, {:shutdown, :session_failed}, state}

  defp stop_reply(state),
    do: {:stop, {:shutdown, :session_failed}, {:error, :session_failed}, state}

  @impl true
  def format_status(status),
    do: Map.merge(status, %{state: :hydra, reason: :redacted, message: :redacted, log: []})
end
