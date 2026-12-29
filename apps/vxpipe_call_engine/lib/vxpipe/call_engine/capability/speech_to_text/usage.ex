defmodule Vxpipe.CallEngine.Capability.SpeechToText.Usage do
  @moduledoc false

  alias Vxpipe.CallEngine.Capability.SpeechToText.State
  alias Vxpipe.CallEngine.Speech.{ConversationalSTT, Event, STTBinding}
  alias Vxpipe.CallEngine.Id
  alias Vxpipe.CallEngine.MediaPolicy.{Effective, Snapshot}
  alias Vxpipe.CallEngine.Provider.SpeechToText.Signal
  alias Vxpipe.CallEngine.Usage.{ProviderContext, SpeechToTextSession}

  @spec start_session(State.t()) :: State.t()
  def start_session(%State{usage: nil} = state) do
    if active?(state), do: start_active_session(state), else: state
  end

  def start_session(%State{} = state), do: state

  defp start_active_session(%State{} = state) do
    with context when is_list(context) <- state.usage_context,
         call_id when is_binary(call_id) <- Keyword.get(context, :call_id),
         participant_id when participant_id == state.identity.participant_id <-
           Keyword.get(context, :participant_id),
         activation_id when is_binary(activation_id) or is_nil(activation_id) <-
           Keyword.get(context, :activation_id),
         %ProviderContext{} = provider <- Keyword.get(context, :provider) do
      session =
        SpeechToTextSession.start(
          state.identity,
          Id.generate(:stt_attempt),
          Id.generate(:speech_service_interval),
          call_id,
          activation_id,
          provider
        )

      %{state | usage: session}
    else
      _not_configured -> state
    end
  end

  # The wrapper still gates audio and the public connected signal on detector readiness.
  def acknowledge(
        %State{session: current, private_allocation: nil, usage: nil} = state,
        allocation,
        %Event{
          kind: :ready,
          readiness: :provider_acknowledged,
          sequence: sequence,
          provider_request_id: id
        }
      ) do
    if accept_ack?(current, allocation, state.readiness_status) do
      state
      |> start_active_session()
      |> observe_signal(%Signal{kind: :connected, provider_sequence: sequence, request_id: id})
    else
      state
    end
  end

  def acknowledge(
        %State{session: current, private_allocation: nil} = state,
        allocation,
        %Event{kind: :recognition_acknowledged} = event
      ) do
    if accept_ack?(current, allocation, state.readiness_status) do
      state = if is_nil(state.usage), do: start_active_session(state), else: state
      metadata(state, event)
    else
      state
    end
  end

  def acknowledge(state, _, _), do: state

  def metadata(%State{usage: nil} = state, %Event{kind: :recognition_window}), do: state

  def metadata(state, %Event{kind: :recognition_window} = event) do
    {session, observations} =
      SpeechToTextSession.observe_window(
        state.usage,
        event.sequence,
        event.audio_duration_ms,
        event.provider_request_id,
        DateTime.utc_now(:millisecond)
      )

    send_observations(state.owner, observations)
    %{state | usage: session}
  end

  def metadata(state, %Event{kind: :recognition_acknowledged} = event) do
    observe_signal(state, %Signal{
      kind: :connected,
      provider_sequence: event.sequence,
      request_id: event.provider_request_id
    })
  end

  @doc false
  def accept_ack?(nil, _, _), do: false
  def accept_ack?(current, allocation, :preparing), do: current == allocation
  def accept_ack?(_, _, _), do: false

  @spec transition(State.t(), State.t()) :: State.t()
  def transition(%State{} = previous, %State{} = updated) do
    if same_session?(previous, updated) do
      updated
    else
      updated
      |> finish_session(:cancelled)
      |> start_session()
    end
  end

  @spec accept_input(State.t()) :: State.t()
  def accept_input(%State{usage: %SpeechToTextSession{} = session} = state) do
    {session, observations} =
      SpeechToTextSession.accept_input(session, DateTime.utc_now(:millisecond))

    send_observations(state.owner, observations)
    %{state | usage: session}
  end

  def accept_input(%State{} = state), do: state

  @spec observe_signal(State.t(), Signal.t()) :: State.t()
  def observe_signal(
        %State{descriptor: %{readiness: :initialized}} = state,
        %Signal{kind: :connected, request_id: nil} = signal
      ) do
    # In the shared protocol contract local initialization only opens the input
    # gate. Existing standalone recognizers keep their own readiness semantics.
    if STTBinding.shared?(state.provider_private), do: state, else: record_signal(state, signal)
  end

  def observe_signal(
        %State{provider_module: ConversationalSTT} = state,
        %Signal{kind: :turn_ended} = signal
      ) do
    # Keep the canonical duration for conversation consumers. The usage owner
    # received each measured native window separately before settlement.
    signal =
      if STTBinding.shared?(state.provider_private),
        do: %{signal | audio_duration_ms: nil},
        else: signal

    record_signal(state, signal)
  end

  def observe_signal(state, signal), do: record_signal(state, signal)

  defp record_signal(%State{usage: %SpeechToTextSession{} = session} = state, %Signal{} = signal) do
    {session, observations} =
      SpeechToTextSession.observe_signal(
        session,
        signal,
        retain_text_measurement?(state.policy),
        DateTime.utc_now(:millisecond)
      )

    send_observations(state.owner, observations)
    %{state | usage: session}
  end

  defp record_signal(%State{} = state, %Signal{}), do: state

  def detach(%State{usage: usage} = state) do
    completed? = usage != nil and MapSet.size(usage.finalized_turns) > 0
    failed? = match?(%{turn: :provider_failed}, state.reported_stall)
    outcome = detach_outcome(failed?, completed?, map_size(state.turn_indexes) > 0)
    finish_session(%{state | usage_context: nil}, outcome)
  end

  @doc false
  def detach_outcome(true, _, _), do: :failed
  def detach_outcome(false, true, false), do: :succeeded
  def detach_outcome(false, _, _), do: :cancelled

  @spec finish_session(State.t(), :succeeded | :failed | :cancelled) :: State.t()
  def finish_session(%State{usage: %SpeechToTextSession{} = session} = state, outcome)
      when outcome in [:succeeded, :failed, :cancelled] do
    {_session, observations} =
      SpeechToTextSession.finish(session, outcome, DateTime.utc_now(:millisecond))

    send_observations(state.owner, observations)
    %{state | usage: nil}
  end

  def finish_session(%State{} = state, outcome)
      when outcome in [:succeeded, :failed, :cancelled],
      do: state

  defp retain_text_measurement?(%Snapshot{effective: %Effective{save_transcripts: true}}),
    do: true

  defp retain_text_measurement?(_policy), do: false

  defp send_observations(_owner, []), do: :ok

  defp send_observations(owner, observations) when is_pid(owner) do
    send(owner, {:vxpipe_usage_observations, self(), observations})
    :ok
  end

  defp active?(%State{session: session, readiness_status: :ready}),
    do: not is_nil(session)

  defp active?(%State{}), do: false

  defp same_session?(%State{session: session}, %State{session: session}),
    do: true

  defp same_session?(%State{}, %State{}), do: false
end
