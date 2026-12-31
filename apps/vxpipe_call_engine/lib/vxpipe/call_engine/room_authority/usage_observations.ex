defmodule Vxpipe.CallEngine.RoomAuthority.UsageObservations do
  @moduledoc false

  alias Vxpipe.CallEngine.Archive.Recorder
  alias Vxpipe.CallEngine.Capability.SpeechToText
  alias Vxpipe.CallEngine.RoomAuthority.{State, UsageSource}
  alias Vxpipe.CallEngine.Usage.Observation

  def detach_speech(state, %{speech_to_text: %{capability: capability}}) do
    _ = SpeechToText.finish_usage(capability)
    drain_speech(state, %{capability => true})
  end

  def detach_speech(state, _connection), do: state

  def finish_speech(state) do
    sources =
      for {_, %{speech_to_text: %{capability: pid}}} <- state.connections,
          is_pid(pid),
          into: %{},
          do: {pid, true}

    :ok = SpeechToText.finish_all_usage(Map.keys(sources))
    drain_speech(state, sources)
  end

  # Each source sends its observations before replying. Drain through one
  # local boundary while the original bindings can still authorize the facts.
  defp drain_speech(state, sources) do
    boundary = make_ref()
    send(self(), boundary)
    drain_speech(state, sources, boundary)
  end

  defp drain_speech(state, sources, boundary) do
    receive do
      {:vxpipe_usage_observations, capability, observations}
      when is_map_key(sources, capability) ->
        state |> record(capability, observations) |> drain_speech(sources, boundary)

      ^boundary ->
        state
    end
  end

  @spec record(State.t(), pid(), [Observation.t()]) :: State.t()
  def record(%State{} = state, capability, observations)
      when is_pid(capability) and is_list(observations) do
    with {:ok, source} <- UsageSource.resolve(state, capability),
         true <- observations != [],
         true <- Enum.all?(observations, &authorized?(&1, source, state)) do
      archive(state, observations)
    else
      _unauthorized_or_invalid -> state
    end
  end

  def record(%State{} = state, _capability, _observations), do: state

  def record_clip(state, key, [_ | _] = observations) when is_list(observations) do
    with {:ok, source} <- UsageSource.resolve_clip(state, key),
         true <- Enum.all?(observations, &authorized_clip?(&1, source, state)) do
      archive(state, observations)
    else
      _ -> state
    end
  end

  def record_clip(state, _, _), do: state

  defp authorized_clip?(%Observation{} = observation, source, state),
    do: same_clip?(observation, source) and authorized?(observation, source, state)

  defp authorized_clip?(_, _, _), do: false

  # Request IDs may change as the provider reports each window. Its
  # configured identity and the room's own attempt must remain unchanged.
  @doc false
  def same_clip?(
        %{
          capability: :speech_to_text,
          call_id: call,
          attempt_id: attempt,
          attribution: %{service_interval_id: service},
          provider: %{name: name, model: model, integration_id: integration}
        },
        %{
          call_id: call,
          attempt_id: attempt,
          service_interval_id: service,
          provider: %{name: name, model: model, integration_id: integration}
        }
      ),
      do: true

  def same_clip?(_, _), do: false

  @spec record_entry(State.t(), pid(), String.t(), pid(), [Observation.t()]) :: State.t()
  def record_entry(%State{} = state, run_pid, activation_id, capability_pid, observations)
      when is_pid(run_pid) and is_binary(activation_id) and is_pid(capability_pid) and
             is_list(observations) do
    with {:ok, source} <- UsageSource.resolve_entry(state, run_pid, activation_id, capability_pid),
         true <- observations != [],
         true <- Enum.all?(observations, &authorized_entry?(&1, source, state)) do
      archive(state, observations)
    else
      _unauthorized_or_invalid -> state
    end
  end

  def record_entry(%State{} = state, _run_pid, _activation_id, _capability_pid, _observations),
    do: state

  @spec record_telephony(State.t(), [Observation.t()]) :: State.t()
  def record_telephony(%State{} = state, observations) when is_list(observations) do
    if observations != [] and Enum.all?(observations, &authorized_telephony?(&1, state)) do
      archive(state, observations)
    else
      state
    end
  end

  defp authorized?(%Observation{} = observation, source, state) do
    attribution = observation.attribution

    observation.tenant_id == state.snapshot.tenant_id and
      Recorder.call_id?(state.archive_recorder, observation.call_id) and
      attribution.room_id == state.snapshot.room_id and
      attribution.incarnation_id == state.snapshot.incarnation_id and
      attribution.participant_id == source.participant_id and
      attribution.activation_id == source.activation_id
  end

  defp authorized?(_observation, _source, _state), do: false

  defp authorized_entry?(%Observation{capability: :text_to_speech} = observation, source, state),
    do: authorized?(observation, source, state)

  defp authorized_entry?(_observation, _source, _state), do: false

  defp authorized_telephony?(%Observation{} = observation, state) do
    attribution = observation.attribution

    observation.capability == :telephony and
      observation.tenant_id == state.snapshot.tenant_id and
      Recorder.call_id?(state.archive_recorder, observation.call_id) and
      attribution.room_id == state.snapshot.room_id and
      attribution.incarnation_id == state.snapshot.incarnation_id and
      present?(attribution.participant_id) and is_nil(attribution.activation_id) and
      present?(attribution.leg_id)
  end

  defp authorized_telephony?(_observation, _state), do: false

  defp archive(state, observations) do
    %{state | archive_recorder: Recorder.usage(state.archive_recorder, observations)}
  end

  defp present?(value), do: is_binary(value) and String.trim(value) != ""
end
