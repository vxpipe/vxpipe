defmodule Vxpipe.Gateway.Media.RoomAudioIngress.PipelineLifecycle do
  @moduledoc false

  alias Vxpipe.CallEngine.MediaPolicy.{Intervals, Snapshot}
  alias Vxpipe.Gateway.Media.RoomAudioIngress.{Readiness, State}

  def change(state, snapshot) do
    participant = state.identity.participant_id

    unchanged? =
      is_nil(state.policy) or
        Intervals.unchanged?(state.policy, snapshot, :audio_input, participant)

    transition(
      Snapshot.room_audio_required?(snapshot, participant),
      is_pid(state.pipeline_pid),
      unchanged?
    )
  end

  # Demand can change without rotating the source's permission interval.
  @doc false
  def transition(false, _running?, _unchanged?), do: :disable
  def transition(true, true, true), do: :retain
  def transition(true, _running?, _unchanged?), do: :replace

  def disable(%State{} = state, snapshot) do
    with :ok <- stop(state) do
      state =
        if state.pipeline_pid,
          do: %{clear(state) | reject_received_through_ms: state.clock.()},
          else: state

      {:ok, release_waiters(%{state | policy: snapshot})}
    end
  end

  def release_waiters(state) do
    Enum.each(state.ready_waiters, &GenServer.reply(&1, :ok))
    %{state | ready_waiters: []}
  end

  @spec launch(State.t()) :: {:ok, State.t()} | {:error, term()}
  def launch(%State{} = state) do
    generation = state.pipeline_generation + 1
    pipeline_id = "#{state.connection_id}:room-audio:#{generation}"

    options =
      Keyword.merge(state.pipeline_options,
        pipeline_id: pipeline_id,
        pipeline_module: state.pipeline,
        owner: self(),
        tenant_id: state.identity.tenant_id,
        room_id: state.identity.room_id,
        incarnation_id: state.identity.incarnation_id,
        participant_id: state.identity.participant_id,
        connection_id: state.connection_id,
        clock_origin_ms: state.configuration.clock_origin_ms
      )

    options =
      case state.configuration do
        %{sample_rate: _, channels: _, frame_samples: _} = config ->
          Keyword.put(
            options,
            :room_format,
            Map.take(config, [:sample_rate, :channels, :frame_samples])
          )

        _legacy_config ->
          options
      end

    case state.pipeline_supervisor.start_audio_pipeline(state.connection_id, options) do
      {:ok, pipeline_pid} ->
        {:ok,
         %{
           state
           | pipeline_generation: generation,
             pipeline_id: pipeline_id,
             pipeline_monitor: Process.monitor(pipeline_pid),
             pipeline_pid: pipeline_pid,
             readiness_resource: %{state.readiness_resource | generation: make_ref()},
             pipeline_ready?: false
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec replace(State.t()) :: {:ok, State.t()} | {:error, term(), State.t()}
  def replace(%State{} = state) do
    with :ok <- stop(state),
         {:ok, state} <- launch(clear(state)) do
      # Ordinary membership changes have no candidate track preparation.
      # Pin the negotiated format before a new packet can claim the decoder.
      case Readiness.restore_track(state) do
        :ok ->
          {:ok, state}

        {:error, reason} ->
          _ = stop(state)
          {:error, reason, clear(state)}
      end
    else
      {:error, reason} -> {:error, reason, clear(state)}
    end
  end

  @spec clear(State.t()) :: State.t()
  def clear(%State{} = state) do
    %{
      state
      | pipeline_id: nil,
        adopted_policy_token: nil,
        pipeline_monitor: nil,
        pipeline_pid: nil,
        readiness_resource: %{state.readiness_resource | generation: make_ref()},
        pipeline_ready?: false
    }
  end

  def stop(%State{pipeline_pid: nil}), do: :ok

  def stop(%State{} = state) do
    Process.demonitor(state.pipeline_monitor, [:flush])
    state.pipeline_supervisor.stop_audio_pipeline(state.connection_id, state.pipeline_pid)
  end
end
