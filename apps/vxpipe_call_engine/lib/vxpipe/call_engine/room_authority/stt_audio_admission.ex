defmodule Vxpipe.CallEngine.RoomAuthority.STTAudioAdmission do
  @moduledoc "Room-owned binding of the selected source recognizer's current audio origin."

  alias Vxpipe.CallEngine.Capability.SpeechToText
  alias Vxpipe.CallEngine.Media.Ingress
  alias Vxpipe.CallEngine.RoomAuthority.State
  alias Vxpipe.CallEngine.SpeechToTextActivitySource

  @spec enable_source_cutover(State.t(), String.t(), pid(), pid()) ::
          {:ok, State.t()} | {:error, term()}
  def enable_source_cutover(%State{} = state, id, capability, ingress) do
    case selected_source(state, id) do
      {:ok, %{source_control?: true} = connection, _agent}
      when not is_nil(state.speech_to_speech_runtime) or connection.controlled_stt? == true ->
        with :ok <- SpeechToText.enable_source_cutover(capability),
             :ok <- Ingress.enable_source_cutover(ingress) do
          # Control belongs to the attachment. A later transfer can replace
          # the recognizer without changing who owns the microphone.
          {:ok, put_in(state.connections[id], Map.put(connection, :controlled_stt?, true))}
        end

      _not_selected ->
        {:ok, state}
    end
  end

  def open_connection_input(%{admission: :main, speech_to_text: %{ingress: ingress}}) do
    _ = Ingress.open(ingress)
    :ok
  end

  def open_connection_input(_connection), do: :ok

  def policy_installed(state, connection_id, ingress) do
    case Map.get(state.connections, connection_id) do
      %{speech_to_text: %{ingress: ^ingress}} -> synchronize(state, connection_id)
      _stale -> :ok
    end
  end

  @spec synchronize(State.t(), String.t()) :: :ok | {:error, term()}
  def synchronize(%State{} = state, connection_id) do
    case selected_source(state, connection_id) do
      {:ok, %{speech_to_text: %{capability: capability}}, _agent} ->
        with {:ok, binding} <- SpeechToText.input_binding(capability) do
          bind_observed(state, connection_id, capability, binding)
        end

      _not_selected ->
        :ok
    end
  end

  def controlled_source(state, id) do
    case selected_source(state, id) do
      {:ok,
       %{
         controlled_stt?: true,
         source_control?: true,
         speech_to_text: %{capability: _, ingress: _}
       } = connection, _agent} ->
        {:ok, connection}

      _ ->
        :error
    end
  end

  defp selected_source(
         %State{participant_transfer_runtime: %{plan: plan}} = state,
         connection_id
       ) do
    agent = selected_agent(state, plan)

    with {:ok, caller} <- Map.fetch(plan.participants, plan.entry_caller),
         %{role: :human, admission: :main, participant_id: source} = connection <-
           Map.get(state.connections, connection_id),
         true <- source == caller.participant_id,
         true <-
           is_binary(agent) or Map.get(connection, :controlled_stt?, false) or
             match?(%{reporting_only?: true}, Map.get(state.speech_to_text_runtime, source)) do
      # The ingress was created for the entry controller. Its raw audio
      # origin can outlive that agent, but never grants turn authority.
      {:ok, connection, SpeechToTextActivitySource.controller_agent_id(plan, source)}
    else
      _not_selected -> :error
    end
  end

  defp selected_source(_state, _connection_id), do: :error

  defp selected_agent(%{speech_to_speech_runtime: %{participant_id: agent}}, _plan), do: agent

  # Caller STT prepares before Entry's destination has a running STS allocation.
  defp selected_agent(%{entry_run: entry}, plan) when not is_nil(entry) do
    receiver = Map.fetch!(plan.participants, plan.entry_receiver)
    if receiver.capabilities.speech_to_speech, do: receiver.participant_id
  end

  defp selected_agent(_state, _plan), do: nil

  # A release requires positive evidence from the selected connection. A
  # routine synchronization may legitimately have no selected caller yet.
  def bind_observed(state, connection_id, capability, binding) do
    with {:ok, %{speech_to_text: %{capability: ^capability, ingress: ingress}} = connection,
          agent} <-
           selected_source(state, connection_id),
         true <-
           binding.identity == %{
             tenant_id: state.snapshot.tenant_id,
             room_id: state.snapshot.room_id,
             incarnation_id: state.snapshot.incarnation_id,
             participant_id: connection.participant_id,
             connection_id: connection_id
           } do
      bind_source(ingress, binding, agent)
    else
      _unready_or_changed -> {:error, :source_origin_unavailable}
    end
  end

  defp bind_source(ingress, binding, nil),
    do:
      Ingress.bind_native_generation(
        ingress,
        binding.allocation_generation,
        binding.source_intervals
      )

  defp bind_source(ingress, binding, agent) do
    origin = binding.audio_origin
    origin = if is_map(origin) and Map.get(origin, :agent_id) == agent, do: origin

    Ingress.bind_native_generation(
      ingress,
      binding.allocation_generation,
      binding.source_intervals,
      origin
    )
  end
end
