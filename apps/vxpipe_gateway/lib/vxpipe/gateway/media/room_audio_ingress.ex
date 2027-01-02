defmodule Vxpipe.Gateway.Media.RoomAudioIngress do
  @moduledoc false

  use GenServer

  @behaviour Vxpipe.CallEngine.Readiness.Adapter

  alias Vxpipe.CallEngine.MediaPolicy.Snapshot
  alias Vxpipe.Gateway.Media.PCMFrame

  alias Vxpipe.Gateway.Media.RoomAudioIngress.{
    FrameProjection,
    PipelineLifecycle,
    PolicyPreparation,
    Readiness,
    State
  }

  alias Vxpipe.Gateway.WebRTC.{AudioPipeline, PCMReuse}

  @call_timeout 5_000

  def start_link(options), do: GenServer.start_link(__MODULE__, options)

  def child_spec(options) do
    %{
      id: {__MODULE__, Keyword.fetch!(options, :connection_id)},
      start: {__MODULE__, :start_link, [options]},
      restart: :temporary
    }
  end

  @spec start_pipeline(pid()) :: :ok | {:error, term()}
  def start_pipeline(ingress), do: safe_call(ingress, :start_pipeline)

  @spec push(pid() | nil, Vxpipe.CallEngine.Media.AudioFrame.t()) ::
          :ok | :disabled | {:error, term()}
  def push(nil, _frame), do: :disabled
  def push(ingress, frame), do: safe_call(ingress, {:push, frame})

  def push(ingress, frame, nil), do: push(ingress, frame)
  def push(ingress, frame, offer), do: safe_call(ingress, {:push_with_pcm, frame, offer})

  @spec await_ready(pid()) :: :ok | {:error, term()}
  def await_ready(ingress), do: safe_call(ingress, :await_ready)

  @impl true
  def readiness(server), do: Readiness.readiness(server)
  def readiness_resources(server), do: Readiness.resources(server)
  def prepare_track(server, track), do: Readiness.prepare_track(server, track)

  def prepare_policy(server, candidate, track, options),
    do: PolicyPreparation.request(server, candidate, track, options)

  def discard_policy(server, token), do: safe_call(server, {:discard_policy, token})

  @impl true
  def readiness_binding(resource), do: Readiness.readiness_binding(resource)

  @impl true
  def init(options), do: {:ok, State.new(options)}

  @impl true
  def handle_call({:adopt_attachment, attachment}, {owner, _}, %{owner: owner} = state),
    do: {:reply, :ok, %{state | attachment: attachment}}

  def handle_call(:readiness_binding, _from, state) do
    {:reply, {:ok, Readiness.binding(state)}, state}
  end

  def handle_call({:prepare_policy, candidate, options}, _from, state) do
    case PolicyPreparation.begin(state, candidate, options) do
      {:ok, prepared, state} -> {:reply, {:ok, prepared}, state}
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  def handle_call({:discard_policy, token}, _from, state) do
    case PolicyPreparation.discard(state, token) do
      {:ok, state} -> {:reply, :ok, state}
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  def handle_call({:policy_readiness_binding, token}, _from, state),
    do: {:reply, PolicyPreparation.binding(state, token), state}

  def handle_call({:confirm_input_track, token, expected, track}, _from, state) do
    current =
      if token, do: PolicyPreparation.binding(state, token), else: {:ok, Readiness.binding(state)}

    with {:ok, binding} <- current,
         true <- Readiness.same_binding?(expected, binding) do
      state =
        if binding.pipeline_id == state.pipeline_id,
          do: %{state | prepared_track: track},
          else: put_in(state.pending_policy.pipeline.prepared_track, track)

      {:reply, :ok, state}
    else
      _changed -> {:reply, {:error, :unavailable}, state}
    end
  end

  def handle_call({:confirm_policy_readiness, token, binding, status}, _from, state) do
    case PolicyPreparation.confirm(state, token, binding, status) do
      {:ok, state} -> {:reply, :ok, state}
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  def handle_call(:start_pipeline, _from, %{policy: nil, pipeline_pid: nil} = state) do
    case PipelineLifecycle.launch(state) do
      {:ok, state} -> {:reply, :ok, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:start_pipeline, _from, state), do: {:reply, {:error, :already_started}, state}

  def handle_call(:await_ready, _from, %{pipeline_ready?: true} = state) do
    {:reply, :ok, state}
  end

  def handle_call(:await_ready, _from, %{policy: %Snapshot{} = policy, pipeline_pid: nil} = state) do
    result =
      if Snapshot.room_audio_required?(policy, state.identity.participant_id),
        do: {:error, :pipeline_unavailable},
        else: :ok

    {:reply, result, state}
  end

  def handle_call(:await_ready, from, state) do
    {:noreply, %{state | ready_waiters: [from | state.ready_waiters]}}
  end

  def handle_call({:push, frame}, _from, state), do: push_frame(frame, nil, state)

  def handle_call(
        {:push_with_pcm, frame, offer},
        {owner, _},
        %{owner: owner, pipeline: AudioPipeline} = state
      ) do
    {:reply, result, state} = push_frame(frame, offer, state)
    if result != :ok or is_nil(state.pipeline_id), do: PCMReuse.retire(offer)
    {:reply, result, state}
  end

  def handle_call({:push_with_pcm, _frame, _offer}, _from, state),
    do: {:reply, {:error, :wrong_owner}, state}

  def handle_call(
        {:vxpipe_apply_media_policy, %Snapshot{room_audio_sources: %MapSet{}} = snapshot},
        from,
        state
      ) do
    case Snapshot.prepare(snapshot, state.policy) do
      {:ok, snapshot} ->
        case PolicyPreparation.install(state, snapshot) do
          {:ok, state} -> {:reply, :ok, state}
          {:error, reason, state} -> {:reply, {:error, reason}, state}
          {:continue, state} -> apply_policy(snapshot, from, state)
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:vxpipe_apply_media_policy, _invalid}, _from, state) do
    {:reply, {:error, :invalid_policy}, state}
  end

  @impl true
  def handle_info(
        {:vxpipe_audio_pipeline_ready, pipeline_id},
        %{pending_policy: %{pipeline: %{pipeline_id: pipeline_id}}} = state
      ),
      do: {:noreply, PolicyPreparation.pipeline_ready(state)}

  def handle_info(
        {:DOWN, monitor, :process, _pipeline, _reason},
        %{pending_policy: %{pipeline: %{pipeline_monitor: monitor}}} = state
      ),
      do: {:noreply, PolicyPreparation.fail(state)}

  def handle_info(
        {:DOWN, monitor, :process, _owner, _reason},
        %{pending_policy: %{monitor: monitor}} = state
      ),
      do: {:noreply, PolicyPreparation.fail(state)}

  def handle_info({:input_policy_expired, token}, %{pending_policy: %{token: token}} = state),
    do: {:noreply, PolicyPreparation.fail(state)}

  def handle_info(
        {:vxpipe_audio_pipeline, pipeline_id, %PCMFrame{} = pcm_frame},
        %{pipeline_id: pipeline_id, policy: %Snapshot{} = policy} = state
      )
      when not is_nil(pipeline_id) do
    sequence_number = state.next_sequence_number
    revision = Snapshot.interval(policy, :audio_input, state.identity.participant_id)
    frame = FrameProjection.normalized(pcm_frame, sequence_number, revision)
    state = %{state | next_sequence_number: sequence_number + 1}

    case state.engine.push_room_audio(state.attachment, frame) do
      :ok ->
        {:noreply, state}

      {:error, reason}
      when reason in [
             :buffer_full,
             :duplicate_frame,
             :stale_policy_revision,
             :stale_sequence,
             :stale_timestamp
           ] ->
        {:noreply, state}

      {:error, reason} ->
        notify_unavailable(state.owner, reason)
        {:stop, :room_audio_unavailable, state}
    end
  end

  def handle_info({:vxpipe_audio_pipeline, _stale_pipeline_id, %PCMFrame{}}, state) do
    {:noreply, state}
  end

  def handle_info(
        {:vxpipe_audio_pipeline_ready, pipeline_id},
        %{pipeline_id: pipeline_id} = state
      ) do
    {:noreply, PipelineLifecycle.release_waiters(%{state | pipeline_ready?: true})}
  end

  def handle_info({:vxpipe_audio_pipeline_ready, _pipeline_id}, state), do: {:noreply, state}

  def handle_info(
        {:DOWN, monitor, :process, _pipeline, reason},
        %{pipeline_monitor: monitor} = state
      ) do
    notify_unavailable(state.owner, reason)
    {:stop, :audio_pipeline_unavailable, PipelineLifecycle.clear(state)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp apply_policy(snapshot, from, state) do
    case PipelineLifecycle.change(state, snapshot) do
      :disable ->
        case PipelineLifecycle.disable(state, snapshot) do
          {:ok, state} -> {:reply, :ok, state}
          {:error, reason} -> {:reply, {:error, reason}, state}
        end

      :retain ->
        {:reply, :ok, %{state | policy: snapshot}}

      :replace ->
        replace_pipeline(snapshot, from, state)
    end
  end

  defp replace_pipeline(snapshot, from, state) do
    case PipelineLifecycle.replace(state) do
      {:ok, state} ->
        {:noreply,
         %{
           state
           | policy: snapshot,
             ready_waiters: [from | state.ready_waiters],
             reject_received_through_ms: state.clock.()
         }}

      {:error, reason, state} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp push_frame(_frame, _offer, %{policy: nil} = state) do
    {:reply, {:error, :policy_unavailable}, state}
  end

  defp push_frame(frame, offer, state) do
    cond do
      not Snapshot.room_audio_required?(state.policy, state.identity.participant_id) ->
        {:reply, :ok, state}

      FrameProjection.stale_transport_frame?(frame, state) ->
        {:reply, {:error, :stale_policy_interval}, state}

      is_nil(state.pipeline_id) ->
        {:reply, {:error, :pipeline_unavailable}, state}

      true ->
        {:reply, safe_pipeline_push(state.pipeline, state.pipeline_id, frame, offer), state}
    end
  end

  defp safe_pipeline_push(pipeline, pipeline_id, frame, offer) do
    if offer,
      do: AudioPipeline.push(pipeline_id, frame, offer),
      else: pipeline.push(pipeline_id, frame)
  catch
    :exit, _reason -> {:error, :pipeline_unavailable}
  end

  defp safe_call(server, message) do
    GenServer.call(server, message, @call_timeout)
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  defp notify_unavailable(owner, reason) do
    send(owner, {:vxpipe_connection_unavailable, {:room_audio, reason}})
  end
end
