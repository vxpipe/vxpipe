defmodule Vxpipe.CallEngine.Capability.SpeechToSpeech.ProviderEvents do
  @moduledoc "Acknowledges provider events and applies them to the owning speech turn."

  alias Vxpipe.CallEngine.Capability.SpeechToSpeech.{
    CallerEvents,
    Input,
    OutputTranscript,
    ProviderUsage,
    ResponseQueue,
    ToolEvents
  }

  alias Vxpipe.CallEngine.Speech.{Event, Session}

  import Vxpipe.CallEngine.Capability.SpeechToSpeech.Output,
    only: [
      admit_reply: 3,
      admit_response: 4,
      admit_next_pending: 1,
      fence_output: 1,
      fence_output: 2,
      drain_output: 1,
      settle_fenced_output: 2,
      stop_unavailable: 2
    ]

  def handle(%Event{kind: :speech_started} = event, state) do
    with :ok <- Session.ack(state.session, event),
         {:ok, state} <- Input.track_turn(state, event.turn_ref),
         {:ok, state} <- CallerEvents.forward(state, event) do
      state =
        if state.held?, do: state, else: %{state | reply_only?: false, denial_window?: false}

      send(
        state.owner,
        {:vxpipe_sts_speech_started, self(), state.agent_id, event.turn_ref}
      )

      case state.active_output do
        nil ->
          {:noreply, state}

        _active when is_map(state.descriptor) and state.descriptor.barge_in == :provider ->
          # The provider owns barge-in: caller onset opens the caller turn but
          # leaves output playing. The provider yields if it chooses to.
          {:noreply, state}

        _active ->
          {_played, state} = fence_output(state)
          {:noreply, state}
      end
    else
      {:error, :pending_caller_overflow} -> stop_unavailable(:pending_caller_overflow, state)
      _failure -> stop_unavailable(:provider_failed, state)
    end
  end

  def handle(%Event{kind: :input_transcript} = event, state) do
    with :ok <- Session.ack(state.session, event),
         {:ok, state} <- CallerEvents.forward(state, event) do
      {:noreply, state}
    else
      _failure -> stop_unavailable(:provider_failed, state)
    end
  end

  def handle(%Event{kind: :turn_ended} = event, state) do
    with :ok <- Session.ack(state.session, event),
         {:ok, state} <- CallerEvents.forward(state, event) do
      state = %{state | input_turns: MapSet.delete(state.input_turns, event.turn_ref)}

      cond do
        MapSet.member?(state.tool_turns, event.turn_ref) ->
          {:noreply, state}

        state.descriptor.response_start? ->
          admit_next_pending(state)

        state.held? ->
          {:noreply, state}

        true ->
          admit_reply(event.turn_ref, event.sequence, state)
      end
    else
      _failure -> stop_unavailable(:provider_failed, state)
    end
  end

  def handle(%Event{kind: kind} = event, state)
      when kind in [:opening_started, :platform_started, :tool_reply_started] do
    case Session.ack(state.session, event) do
      :ok -> admit_reply(event.turn_ref, event.sequence, state)
      {:error, _reason} -> stop_unavailable(:provider_failed, state)
    end
  end

  def handle(%Event{kind: :response_started} = event, state) do
    case Session.ack(state.session, event) do
      :ok -> admit_response(event.turn_ref, event.response_context, event.sequence, state)
      {:error, _reason} -> stop_unavailable(:provider_failed, state)
    end
  end

  def handle(%Event{kind: :output_transcript} = event, state) do
    with :ok <- Session.ack(state.session, event) do
      if state.descriptor.llm_reply? and event.final and is_integer(event.audio_end_ms) do
        send(
          state.owner,
          {:vxpipe_sts_llm_receipt, self(), event.turn_ref, event.text, event.audio_end_ms}
        )
      end

      OutputTranscript.accept(event, state)
    else
      _failure -> stop_unavailable(:provider_failed, state)
    end
  end

  def handle(%Event{kind: :output_completed} = event, state) do
    with :ok <- Session.ack(state.session, event) do
      case state.active_output do
        %{output: %{ref: ref}} when ref == event.request_ref ->
          drain_output(state)

        _fenced ->
          # Fence-terminal marker for an already-fenced turn: release the
          # channel slot with zero egress, publish nothing, then admit any
          # queued turn whose policy still allows it.
          _ = settle_fenced_output(state, event)
          admit_next_pending(state)
      end
    else
      _failure -> stop_unavailable(:provider_failed, state)
    end
  end

  def handle(%Event{kind: :interrupted} = event, state) do
    with :ok <- Session.ack(state.session, event) do
      if MapSet.member?(state.fenced_turns, event.turn_ref) do
        {:noreply, %{state | fenced_turns: MapSet.delete(state.fenced_turns, event.turn_ref)}}
      else
        case state.active_output do
          %{provider_turn: turn} when turn == event.turn_ref ->
            {_played, state} = fence_output(state, :provider_reported)
            {:noreply, state}

          _other ->
            send(
              state.owner,
              {:vxpipe_sts_interrupted, self(), state.agent_id, event.turn_ref, 0, :no_prefix,
               event.sequence}
            )

            ResponseQueue.interrupted(event.turn_ref, state)
        end
      end
    else
      _failure -> stop_unavailable(:provider_failed, state)
    end
  end

  def handle(%Event{kind: :input_submitted} = event, state) do
    case Session.ack(state.session, event) do
      :ok -> {:noreply, state}
      {:error, _reason} -> stop_unavailable(:provider_failed, state)
    end
  end

  def handle(%Event{kind: :provider_usage} = event, state) do
    case Session.ack(state.session, event) do
      :ok ->
        observations =
          ProviderUsage.observations(
            state.usage_context,
            state.descriptor,
            event.usage
          )

        unless observations == [] do
          send(state.owner, {:vxpipe_usage_observations, self(), observations})
        end

        {:noreply, state}

      _failure ->
        stop_unavailable(:provider_failed, state)
    end
  end

  def handle(%Event{kind: kind} = event, state)
      when kind in [:tool_call, :tool_cancelled] do
    with :ok <- Session.ack(state.session, event),
         {:ok, state} <- ToolEvents.forward(state, event) do
      {:noreply, state}
    else
      {:error, :pending_tool_overflow} -> stop_unavailable(:pending_tool_overflow, state)
      {:error, :stale_tool_origin} -> stop_unavailable(:stale_tool_origin, state)
      {:error, :tool_not_permitted} -> stop_unavailable(:tool_not_permitted, state)
      _failure -> stop_unavailable(:provider_failed, state)
    end
  end

  def handle(_event, state), do: stop_unavailable(:invalid_provider_message, state)
end
