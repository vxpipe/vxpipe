defmodule Vxpipe.CallEngine.Speech.STTStream do
  @moduledoc "Runs one configured recognition protocol in the existing supervised provider process."
  use GenServer
  alias Vxpipe.CallEngine.Provider.SpeechToText.Signal

  alias Vxpipe.CallEngine.Speech.{
    Channel,
    Event,
    RecognitionWindows,
    STTBinding,
    STTProvider,
    STTSegments
  }

  @derive {Inspect, only: [:last_sequence]}
  defstruct [
    :channel,
    :wire,
    :wire_module,
    :protocol,
    :decoder,
    :descriptor,
    :segments,
    acknowledgements: [],
    last_sequence: -1,
    windows: RecognitionWindows.new(),
    last_final_turn: -1,
    turns: %{}
  ]

  def start_link(adapter, options),
    do: STTProvider.start_link(__MODULE__, Keyword.put(options, :adapter, adapter))

  def push_audio(pid, audio), do: GenServer.call(pid, {:push_audio, audio}, 5_000)
  def input_activity(pid, :ended), do: GenServer.call(pid, :force_end_turn, 5_000)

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
    private = Keyword.fetch!(options, :private)
    adapter = Keyword.fetch!(options, :adapter)
    module = Keyword.get(private, :wire_module, adapter.wire_module())
    opts = Keyword.get(private, :wire_options, [])

    with {:ok, offer} <- STTBinding.authorize(adapter, descriptor, private),
         true <- valid_wire?(module, opts),
         :ok <- Channel.bind(channel),
         connection = adapter.connection_options(Keyword.fetch!(private, :config)),
         {:ok, wire} <-
           module.start_link(owner: self(), connection: connection, transport_options: opts) do
      state = %__MODULE__{
        channel: channel,
        descriptor: descriptor,
        protocol: offer.protocol,
        segments: segments(offer.protocol.features(), private),
        wire: wire,
        wire_module: module
      }

      initialize(state, offer.upstream)
    else
      _ -> {:stop, :initialization_failed}
    end
  end

  defp segments(%{boundary: :independent_segments, endpointing: :provider_gap}, private) do
    %STTSegments{local?: Keyword.get(private, :local_endpointing, false)}
  end

  defp segments(_, _), do: nil

  defp initialize(state, upstream) do
    settings = Map.put(state.descriptor.settings, :upstream, upstream)

    with {:ok, decoder} <-
           state.protocol.init(state.wire_module, state.wire, settings),
         {:ok, state} <- initialized(%{state | decoder: decoder}) do
      {:ok, state}
    else
      _ ->
        _ = state.protocol.close(state.wire_module, state.wire)
        {:stop, :initialization_failed}
    end
  end

  defp initialized(%{descriptor: %{readiness: :initialized}} = state),
    do: emit(state, :ready, readiness: :initialized)

  defp initialized(state), do: {:ok, state}

  @impl true
  def handle_call({:push_audio, audio}, _from, state) do
    case state.protocol.audio(state.wire_module, state.wire, audio) do
      :ok -> {:reply, :ok, state}
      {:error, _reason} -> fail_call(state)
    end
  catch
    :exit, _reason -> fail_call(state)
  end

  def handle_call(:force_end_turn, _from, %{descriptor: %{turn_finalize?: false}} = state),
    do: {:reply, {:error, :unsupported_operation}, state}

  def handle_call(:force_end_turn, _from, %{turns: turns} = state) when map_size(turns) == 0,
    do: {:reply, :ok, state}

  def handle_call(:force_end_turn, _from, state) do
    case state.protocol.finalize(state.wire_module, state.wire) do
      :ok -> {:reply, :ok, state}
      {:error, :unsupported_operation} = error -> {:reply, error, state}
      {:error, _reason} -> fail_call(state)
    end
  catch
    :exit, _reason -> fail_call(state)
  end

  def handle_call(:close, _from, state) do
    case state.protocol.close(state.wire_module, state.wire) do
      :ok -> {:stop, :normal, :ok, state}
      _error -> fail_call(state)
    end
  catch
    :exit, _reason -> fail_call(state)
  end

  @impl true
  def handle_info(
        {:vxpipe_stt_transport, wire, {:message, payload}},
        %{wire: wire} = state
      ) do
    with {:ok, signals, decoder} when is_list(signals) <-
           state.protocol.decode(payload, state.decoder),
         {:ok, next} <- deliver(signals, %{state | decoder: decoder}) do
      {:noreply, next}
    else
      _ -> stop_session(state)
    end
  end

  def handle_info(
        {:vxpipe_stt_transport, wire, {:closed, _reason}},
        %{wire: wire} = state
      ),
      do: stop_session(state)

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def format_status(status) do
    status
    |> Map.put(:state, :recognition_stream)
    |> Map.put(:message, :redacted)
    |> Map.put(:reason, :redacted)
    |> Map.put(:log, [])
  end

  defp deliver([], state), do: {:ok, state}

  defp deliver([%Signal{provider_sequence: seq} = signal | rest], state)
       when is_integer(seq) and seq >= 0 do
    if seq <= state.last_sequence do
      deliver(rest, state)
    else
      with {:ok, next} <- publish(signal, state), do: deliver(rest, %{next | last_sequence: seq})
    end
  end

  defp deliver([{:acknowledged, id} | rest], %{descriptor: %{readiness: :initialized}} = state) do
    # One genuine ID and one distinct conflicting ID exhaust the evidence.
    ids = state.acknowledgements

    if length(ids) < 2 and id not in ids and Event.valid_request_id?(id) do
      with {:ok, next} <- emit(state, :recognition_acknowledged, provider_request_id: id),
           do: deliver(rest, %{next | acknowledgements: [id | ids]})
    else
      deliver(rest, state)
    end
  end

  defp deliver([input | rest], %{segments: %STTSegments{} = segments} = state) do
    with {:ok, next, events} <- STTSegments.accept(segments, input),
         :ok <- publish_segments(state, events) do
      deliver(rest, %{state | segments: next})
    end
  end

  defp deliver(_, _), do: {:error, :invalid_message}

  defp publish_segments(_, []), do: :ok

  defp publish_segments(state, [{kind, fields} | rest]) do
    with {:ok, _} <- emit(state, kind, fields), do: publish_segments(state, rest)
  end

  defp publish(%Signal{kind: :connected} = signal, state) do
    emit(state, :ready,
      readiness: :provider_acknowledged,
      provider_request_id: signal.request_id
    )
  end

  defp publish(%Signal{kind: :turn_started, provider_turn_index: index}, state)
       when index <= state.last_final_turn or is_map_key(state.turns, index), do: {:ok, state}

  defp publish(%Signal{kind: :turn_started} = signal, state) do
    turn_ref = make_ref()

    case Event.emit(state.channel, :speech_started,
           turn_ref: turn_ref,
           provider_request_id: signal.request_id
         ) do
      :ok ->
        state = %{state | turns: Map.put(state.turns, signal.provider_turn_index, turn_ref)}
        emit_initial_transcript(state, signal, turn_ref)

      :discarded ->
        {:ok, state}

      {:error, _reason} = error ->
        error
    end
  end

  defp publish(%Signal{kind: :transcript_updated} = signal, state),
    do: emit_turn(state, signal, :transcript, [])

  defp publish(%Signal{kind: :eager_turn_ended} = signal, state),
    do: emit_turn(state, signal, :eager_turn_ended, endpointing: :provider_semantic)

  defp publish(%Signal{kind: :turn_resumed} = signal, state),
    do: emit_turn(state, signal, :turn_resumed, [])

  defp publish(%Signal{kind: :turn_ended, provider_turn_index: index}, state)
       when not is_map_key(state.turns, index), do: {:ok, state}

  defp publish(%Signal{kind: :turn_ended} = signal, state) do
    {signal, state} = final_window(signal, state)

    with {:ok, state} <-
           emit_turn(state, signal, :turn_ended, endpointing: state.descriptor.endpointing) do
      {:ok,
       %{
         state
         | turns: Map.delete(state.turns, signal.provider_turn_index),
           last_final_turn: max(state.last_final_turn, signal.provider_turn_index)
       }}
    end
  end

  defp publish(%Signal{kind: :failed}, _state), do: {:error, :provider_failed}
  defp publish(%Signal{}, state), do: {:ok, state}

  defp final_window(%Signal{audio_window: nil} = signal, state), do: {signal, state}

  defp final_window(signal, state) do
    case RecognitionWindows.add(state.windows, signal.audio_window) do
      {:ok, windows} -> {signal, %{state | windows: windows}}
      :unmeasured -> {%{signal | audio_duration_ms: nil}, state}
    end
  end

  defp emit(state, kind, fields) do
    case Event.emit(state.channel, kind, fields) do
      :ok -> {:ok, state}
      :discarded -> {:ok, state}
      {:error, _reason} = error -> error
    end
  end

  defp emit_turn(state, signal, kind, extra) do
    case Map.fetch(state.turns, signal.provider_turn_index) do
      {:ok, turn_ref} ->
        fields = turn_fields(kind, turn_ref, signal) ++ extra

        emit(state, kind, fields)

      :error ->
        {:ok, state}
    end
  end

  defp turn_fields(:turn_resumed, turn_ref, signal),
    do: [turn_ref: turn_ref, provider_request_id: signal.request_id]

  defp turn_fields(kind, turn_ref, signal) when kind in [:turn_ended, :eager_turn_ended] do
    [
      turn_ref: turn_ref,
      text: signal.text || "",
      provider_request_id: signal.request_id,
      audio_duration_ms: signal.audio_duration_ms
    ]
  end

  defp turn_fields(_kind, turn_ref, signal),
    do: [
      turn_ref: turn_ref,
      text: signal.text || "",
      provider_request_id: signal.request_id
    ]

  defp emit_initial_transcript(state, %{text: text}, _turn_ref) when text in [nil, ""],
    do: {:ok, state}

  defp emit_initial_transcript(state, signal, turn_ref) do
    emit(state, :transcript,
      turn_ref: turn_ref,
      text: signal.text,
      provider_request_id: signal.request_id
    )
  end

  defp stop_session(state) do
    _ = state.protocol.close(state.wire_module, state.wire)
    {:stop, {:shutdown, :session_failed}, state}
  catch
    :exit, _reason -> {:stop, {:shutdown, :session_failed}, state}
  end

  defp fail_call(state) do
    {:stop, {:shutdown, :session_failed}, {:error, :session_failed}, state}
  end

  defp valid_wire?(module, options) do
    is_atom(module) and is_list(options) and Keyword.keyword?(options) and
      Code.ensure_loaded?(module) and function_exported?(module, :start_link, 1) and
      function_exported?(module, :send_audio, 2) and function_exported?(module, :close, 1)
  end
end
