defmodule Vxpipe.CallEngine.Media.Ingress.Readiness do
  @moduledoc false

  alias Vxpipe.CallEngine.Capability.SpeechToText
  alias Vxpipe.CallEngine.Media.Ingress.AudioOrigin
  alias Vxpipe.CallEngine.MediaPolicy.{Snapshot, SpeechToTextDemand}
  alias Vxpipe.CallEngine.Readiness.Resource

  def media_format(ingress) do
    with {:ok, binding} <- call(ingress, :readiness_binding),
         {:ok, provider} <- input_binding(binding, :current),
         :ok <- validate_provider(binding, provider) do
      {:ok, provider.media_format}
    end
  end

  def readiness(ingress) do
    with {:ok, resource, status, _dependencies} <- observe(ingress),
         do: {:ok, resource, status}
  end

  # Match the whole prepared input, including its track, when a retained
  # recognizer retires between graph collection and handoff.
  def input_status(%Resource{instance: ingress} = input, provider, deadline) do
    with {:ok, binding} <- current_binding(ingress, deadline),
         {:ok, current} <-
           SpeechToText.current_input_binding(binding.capability, remaining(deadline)),
         :ok <- validate_provider(binding, current),
         true <- current.resource == provider or current.retired_resource == provider,
         {:ok, ^binding} <- current_binding(ingress, deadline),
         {:ok, ^input, status, _} <- report(binding, %{current | resource: provider}) do
      {:ok, current, status}
    else
      _changed -> {:error, :unavailable}
    end
  end

  defp current_binding(ingress, deadline) do
    case remaining(deadline) do
      0 -> {:error, :deadline_elapsed}
      timeout -> call(ingress, :readiness_binding, timeout)
    end
  end

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  def resources(ingress, provider \\ :current) do
    with {:ok, resource, _status, dependencies} <- observe(ingress, provider, :resources),
         do: {:ok, [resource | dependencies]}
  end

  def readiness_binding(%Resource{
        instance: ingress,
        binding: {_connection, :prepared_speech, provider}
      }) do
    with {:ok, resource, status, _dependencies} <- observe(ingress, provider),
         do: {:ok, resource, status}
  end

  def readiness_binding(%Resource{instance: ingress}), do: readiness(ingress)

  def prepare_track(ingress, track, selection \\ :current) do
    with :ok <- validate_track(track),
         {:ok, binding} <- call(ingress, :readiness_binding),
         :ok <- validate_track_binding(binding, track) do
      if binding.prepared_track == track and selection == :current do
        :ok
      else
        with {:ok, provider} <- input_binding(binding, selection),
             :ok <- validate_provider(binding, provider),
             :ok <- validate_interval(binding, provider, selection),
             :ok <- validate_format(track, provider.media_format) do
          call(ingress, {:prepare_track, binding.resource, track})
        end
      end
    end
  end

  # One synthetic gap has its own slot. It consumes no caller capacity
  # even while a delayed pre-hold frame is waiting for acknowledgement.
  def capacity?(state, bytes) do
    frames = :queue.len(state.queue) + if(state.in_flight, do: 1, else: 0)

    frames - state.gap.count < state.maximum_frames and
      state.total_bytes + bytes <= state.maximum_bytes
  end

  def binding(state) do
    interval =
      if state.policy,
        do: Snapshot.interval(state.policy, :speech_to_text, state.identity.participant_id)

    resource = %{
      state.readiness_resource
      | policy_interval: interval,
        configuration:
          Resource.signature({state.readiness_resource.configuration, state.prepared_track})
    }

    capacity? = capacity?(state, 1)

    origin_ready? =
      AudioOrigin.current?(
        state.audio_origin,
        state.policy,
        state.identity.participant_id,
        state.activity_agent_id
      )

    %{
      resource: resource,
      identity: state.identity,
      capability: state.capability,
      activity_agent_id: state.activity_agent_id,
      audio_origin: state.audio_origin,
      native_generation: state.native_generation,
      controlled_intervals:
        if(state.source_cutover?,
          do: SpeechToTextDemand.source_intervals(state.policy, state.identity.participant_id)
        ),
      source_epoch: state.source_epoch,
      source_cutover_pending?: state.source_cutover_pending?,
      prepared_track: state.prepared_track,
      track_id: state.track_id,
      capacity?: capacity?,
      available?:
        interval != nil and state.policy_demand? and state.prepared_track != nil and capacity? and
          origin_ready? and not state.source_cutover_pending?
    }
  end

  def validate_track_binding(binding, track) do
    cond do
      binding.track_id != nil and binding.track_id != track.track_id -> {:error, :wrong_track}
      binding.prepared_track not in [nil, track] -> {:error, :track_already_prepared}
      true -> :ok
    end
  end

  defp observe(ingress, selection \\ :current, purpose \\ :probe) do
    with {:ok, binding} <- call(ingress, :readiness_binding),
         {:ok, provider} <- input_binding(binding, selection),
         :ok <- validate_interval(binding, provider, selection),
         {:ok, current} <- call(ingress, :readiness_binding),
         :ok <- check_binding(binding, current, provider, selection, purpose) do
      case validate_provider(current, provider) do
        :ok -> report(prepare_binding(current, provider), provider)
        {:error, _reason} -> {:ok, current.resource, :failed, []}
      end
    else
      :recapture -> {:error, :room_changed}
      _unavailable_or_changed -> {:error, :unavailable}
    end
  end

  defp check_binding(same, same, _provider, _selection, _purpose), do: :ok

  # A transfer may pin the live recognizer without preparing a new policy.
  # If that recognizer finishes connecting between reads, discard the sample
  # and let the handoff owner recapture it under the original hold and deadline.
  defp check_binding(
         %{activity_agent_id: nil, controlled_intervals: intervals} = prior,
         %{native_generation: generation} = current,
         %{
           status: :ready,
           allocation_generation: expected,
           source_intervals: intervals,
           resource: resource
         } = provider,
         selection,
         purpose
       )
       when is_reference(generation) and is_map(intervals) and
              (selection == :current or (selection == resource and is_binary(resource.binding))) do
    if current == %{prior | native_generation: generation} and
         (selection == :current or
            (resource.policy_interval == current.resource.policy_interval and
               validate_provider(current, provider) == :ok)) do
      inspection = if selection == :current, do: :current, else: purpose
      installation(prior.native_generation, generation, expected, inspection)
    else
      :changed
    end
  end

  # Recovery can collect the current graph while caller audio connects.
  # Accept only the first complete binding for this exact recognizer.
  defp check_binding(
         %{activity_agent_id: agent, controlled_intervals: intervals, audio_origin: nil} = prior,
         %{available?: true, native_generation: generation, audio_origin: origin} = current,
         %{
           status: :ready,
           allocation_generation: expected,
           source_intervals: intervals,
           audio_origin: expected_origin,
           resource: resource
         },
         :current,
         :resources
       )
       when is_binary(agent) and is_map(intervals) and is_reference(generation) and is_map(origin) do
    if initial_installation?(prior, current) and
         resource.policy_interval == current.resource.policy_interval and
         matching_origin?(generation, expected, origin, expected_origin),
       do: :ok,
       else: :changed
  end

  # The live recognizer can finish connecting while a separate candidate
  # is preparing. Reject this sample. Only the handoff owner can recapture
  # the graph under the original hold, lease and deadline.
  defp check_binding(
         %{controlled_intervals: intervals} = prior,
         current,
         %{resource: selected} = provider,
         %Resource{binding: {_, :prepared_policy, _}} = selected,
         :resources
       )
       when is_map(intervals) do
    if validate_provider(prior, provider) == :ok and provider.status != :failed and
         initial_installation?(prior, current),
       do: :recapture,
       else: :changed
  end

  defp check_binding(_, _, _, _, _), do: :changed

  defp initial_installation?(prior, current) do
    current == %{
      prior
      | native_generation: current.native_generation,
        audio_origin: current.audio_origin,
        available?: current.available?
    } and
      (not prior.available? or current.available?) and
      first_binding?(
        prior.native_generation,
        current.native_generation,
        prior.audio_origin,
        current.audio_origin
      )
  end

  @doc false
  def first_binding?(generation, next, origin, observed) do
    (is_nil(generation) or generation == next) and (is_nil(origin) or origin == observed) and
      (generation != next or origin != observed)
  end

  @doc false
  def matching_origin?(ref, ref, %{allocation_generation: ref} = origin, origin), do: true
  def matching_origin?(_, _, _, _), do: false

  @doc false
  def installation(nil, ref, ref, :current), do: :ok
  def installation(nil, ref, ref, :resources), do: :recapture
  def installation(_, _, _, _), do: :changed

  defp input_binding(binding, :current), do: SpeechToText.input_binding(binding.capability)

  defp input_binding(binding, %Resource{} = provider),
    do: SpeechToText.input_binding(binding.capability, provider)

  defp input_binding(_binding, _selection), do: {:error, :unavailable}

  defp validate_interval(_binding, _provider, :current), do: :ok

  defp validate_interval(binding, provider, _selection) do
    if binding.resource.policy_interval in provider.policy_intervals,
      do: :ok,
      else: {:error, :policy_not_prepared}
  end

  defp prepare_binding(
         binding,
         %{resource: %{binding: {_id, :prepared_policy, _token}}} = provider
       ) do
    resource = %{
      binding.resource
      | binding: {binding.identity.connection_id, :prepared_speech, provider.resource},
        policy_interval: provider.resource.policy_interval
    }

    %{
      binding
      | resource: resource,
        available?:
          resource.policy_interval != nil and binding.prepared_track != nil and binding.capacity?
    }
  end

  defp prepare_binding(binding, _provider), do: binding

  defp report(binding, provider) do
    resource = %{
      binding.resource
      | configuration:
          Resource.signature(
            {binding.resource.configuration, %{provider.resource | policy_interval: nil}}
          )
    }

    status =
      cond do
        provider.status == :failed ->
          :failed

        binding.prepared_track != nil and
            validate_format(binding.prepared_track, provider.media_format) != :ok ->
          :failed

        not binding.available? ->
          :preparing

        not native_origin_current?(binding, provider) ->
          :preparing

        resource.policy_interval != provider.resource.policy_interval ->
          :preparing

        true ->
          provider.status
      end

    {:ok, resource, status, [provider.resource]}
  end

  defp native_origin_current?(%{activity_agent_id: nil}, _provider), do: true

  defp native_origin_current?(%{resource: %{binding: {_id, :prepared_speech, _provider}}}, _),
    do: true

  defp native_origin_current?(%{audio_origin: origin}, %{audio_origin: origin})
       when is_map(origin),
       do: true

  defp native_origin_current?(_binding, _provider), do: false

  defp validate_provider(binding, %{identity: identity, resource: %Resource{} = resource}) do
    if identity == binding.identity and resource.kind == :speech_to_text and
         resource.instance == binding.capability and
         resource.scope == {:participant, identity.participant_id} and
         valid_provider_binding?(resource.binding, identity.connection_id) and
         Resource.bound?(resource),
       do: :ok,
       else: {:error, :wrong_connection}
  end

  defp validate_provider(_binding, _provider), do: {:error, :unavailable}

  defp valid_provider_binding?(connection, connection), do: true

  defp valid_provider_binding?({connection, :prepared_policy, token}, connection),
    do: is_reference(token)

  defp valid_provider_binding?(_binding, _connection), do: false

  defp validate_format(track, %{codec: codec, sample_rate: sample_rate}) do
    if track.codec == codec and track.sample_rate == sample_rate,
      do: :ok,
      else: {:error, :unsupported_audio}
  end

  defp validate_format(_track, _format), do: {:error, :unsupported_audio}

  defp validate_track(
         %{track_id: id, codec: codec, sample_rate: rate, channels: channels} = track
       )
       when is_binary(id) and byte_size(id) > 0 and is_atom(codec) and not is_nil(codec) and
              is_integer(rate) and rate > 0 and channels in [1, 2] and map_size(track) == 4,
       do: :ok

  defp validate_track(_track), do: {:error, :invalid_track}

  defp call(ingress, message, timeout \\ 1_000) do
    GenServer.call(ingress, message, min(timeout, 1_000))
  catch
    :exit, _reason -> {:error, :unavailable}
  end
end
