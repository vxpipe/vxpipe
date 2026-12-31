defmodule Vxpipe.CallEngine.RoomAuthority.SpeechReplies do
  @moduledoc "Routes authorized caller turns through one participant conversation and its speech output."
  alias Vxpipe.CallEngine.AgentRuntime.Coordinator
  alias Vxpipe.CallEngine.Capability.SpeechToSpeech

  alias Vxpipe.CallEngine.RoomAuthority.{
    CallerTranscript,
    FirstMessage,
    InputTurns,
    OutputHistory,
    State,
    TurnState
  }

  alias Vxpipe.CallEngine.RoomAuthority.SpeechToSpeech.{Evidence, HangupSource}
  alias Vxpipe.CallEngine.Speech.LLMReply

  @derive {Inspect, only: [:sequence]}
  defstruct [
    :owner,
    :generation,
    :reducer,
    :ref,
    :command,
    :id,
    :interrupted_output,
    :replacement,
    pending: [],
    sequence: 0,
    interrupted?: false,
    recognition_gap?: false
  ]

  def committed(
        %{
          speech_to_speech_runtime: %{reply_source: :agent},
          speech_to_speech_capability: %{pid: owner, participant_id: agent},
          text_capability: %{participant_id: agent}
        } = state,
        key,
        %{permitted_final?: true, command_id: id, evidence: %{turn_ref: key}} = turn
      ) do
    current = current(state, owner)
    authorized? = state.sts_last_input == id and authorized?(state, owner, turn.evidence)
    queued? = List.keymember?(current.pending, key, 0)

    cond do
      not fresh?(authorized?, LLMReply.admitted?(current.reducer, key), queued?) ->
        state

      is_nil(current.id) and slot_free?(state) ->
        dispatch(state, current, key, turn)

      length(current.pending) < 16 ->
        %{state | speech_reply: %{current | pending: current.pending ++ [{key, turn}]}}

      true ->
        unavailable(state)
    end
  end

  def committed(state, _, _), do: state

  @doc false
  def fresh?(true, false, false), do: true
  def fresh?(_, _, _), do: false

  defp dispatch(state, current, key, turn) do
    with {connection_id, connection} <- Evidence.agent_connection(state),
         false <- State.caller_input_held?(state, connection.participant_id),
         {:ok, reducer, {:infer, ref, _, _}} <-
           LLMReply.admit(
             current.reducer,
             current.generation,
             key,
             make_ref(),
             :committed,
             turn.last_text
           ) do
      reply = %{current | ref: ref, reducer: reducer, id: turn.command_id}

      state =
        InputTurns.dispatch_speech_reply(
          %{state | speech_reply: reply},
          connection_id,
          connection,
          turn
        )

      if Map.has_key?(state.agent_turns, {connection_id, turn.correlation_id, turn.command_id}),
        do: HangupSource.caller(state, turn),
        else: release_unspoken(state, reply)
    else
      {:error, _} -> unavailable(state)
      _ -> state
    end
  end

  defp current(%{speech_reply: %{owner: owner} = current}, owner), do: current

  defp current(_, owner) do
    generation = make_ref()
    %__MODULE__{owner: owner, generation: generation, reducer: LLMReply.new(generation)}
  end

  def owns?(
        %{speech_reply: %{id: id, owner: owner}, speech_to_speech_capability: %{pid: owner}},
        %{id: id}
      ),
      do: true

  def owns?(_, _), do: false

  def correlate(%{speech_reply: %{ref: ref, command: command}}, ref, turn)
      when not is_nil(command),
      do: %{turn | command_id: command.id, correlation_id: command.correlation_id}

  def correlate(_, _, turn), do: turn

  def append(%{speech_to_speech_capability: %{pid: pid}} = state, command, text) do
    reply = current(state, pid)

    cond do
      reply.id == command.id -> submit(state, reply, command, text)
      not is_nil(reply.id) -> state
      true -> begin_output(state, reply, command, text)
    end
  end

  def append(state, _, _), do: state

  defp begin_output(state, reply, command, text) do
    kind =
      if FirstMessage.playing?(state) and state.first_message.mode == :fixed,
        do: :fixed,
        else: :generated

    case LLMReply.admit(reply.reducer, reply.generation, make_ref(), make_ref(), kind, text) do
      {:ok, reducer, {:infer, ref, _, _}} ->
        submit(state, %{reply | id: command.id, ref: ref, reducer: reducer}, command, text)

      {:ok, reducer, {:speak, ref, _} = action} ->
        transmit(
          state,
          %{reply | id: command.id, ref: ref, command: command, reducer: reducer},
          action
        )

      _ ->
        unavailable(state)
    end
  end

  defp submit(state, reply, command, text) do
    sequence = reply.sequence + 1
    text = if reply.sequence == 0, do: text, else: " " <> text

    case LLMReply.append(reply.reducer, reply.ref, sequence, :speaker, text) do
      {:ok, reducer, action} ->
        transmit(state, %{reply | command: command, reducer: reducer, sequence: sequence}, action)

      :ignored ->
        state

      _ ->
        unavailable(state)
    end
  end

  def speaking?(%{speech_reply: %{command: command}}, command) when not is_nil(command), do: true
  def speaking?(_, _), do: false

  # A typed turn or opening owns generation before it produces its first words.
  defp slot_free?(state),
    do:
      map_size(state.agent_turns) == 0 and not FirstMessage.playing?(state) and
        not State.waiting_for_data?(state)

  def resume_pending(%{speech_reply: %{id: nil, pending: [_ | _] = pending} = reply} = state) do
    if slot_free?(state), do: release_pending(state, %{reply | pending: []}, pending), else: state
  end

  def resume_pending(state), do: state

  def interrupter(%{speech_reply: %{ref: ref, replacement: replacement}}, ref, _)
      when not is_nil(replacement), do: replacement

  def interrupter(_, _, turn),
    do: %{
      participant_id: turn.agent_id,
      connection_id: turn.connection_id,
      command_id: turn.command_id,
      correlation_id: turn.correlation_id
    }

  def replaced(%{speech_reply: %{command: nil, ref: ref} = reply} = state, _)
      when is_reference(ref),
      do: release_unspoken(state, %{reply | pending: []})

  def replaced(%{speech_reply: %{command: command} = reply} = state, interrupter)
      when not is_nil(command) do
    reply = %{reply | replacement: interrupter, pending: []}
    transmit(%{state | speech_reply: reply}, reply, {:cancel, reply.ref})
  end

  def replaced(state, _), do: state

  def failed(%{speech_reply: %{id: id, replacement: replacement}} = state, %{id: id})
      when not is_nil(replacement), do: state

  def failed(%{speech_reply: %{id: id, interrupted?: true}} = state, %{id: id}), do: state

  def failed(%{speech_reply: %{id: id} = reply} = state, %{id: id}) do
    if reply.command do
      transmit(state, reply, {:cancel, reply.ref})
    else
      release_unspoken(state, reply)
    end
  end

  def failed(state, _), do: state

  defp release_unspoken(state, reply) do
    {:ok, reducer} = LLMReply.abandon(reply.reducer, reply.ref)
    advance(state, reply, reducer)
  end

  def finish(%{speech_reply: %{command: nil} = reply} = state, command) do
    _ = OutputHistory.settle(state, command)

    state
    |> TurnState.complete(command)
    |> FirstMessage.complete(command)
    |> release_unspoken(reply)
  end

  def finish(%{speech_reply: reply} = state, _command) do
    case LLMReply.finish(reply.reducer, reply.ref) do
      {:ok, reducer, action} ->
        transmit(state, %{reply | reducer: reducer}, action)

      :ignored ->
        state
    end
  end

  defp transmit(state, reply, action) do
    case SpeechToSpeech.reply(reply.owner, action) do
      :ok -> TurnState.admit_output(%{state | speech_reply: reply}, reply.command)
      {:error, :stale_request} -> state
      _ -> unavailable(state)
    end
  catch
    :exit, _ -> unavailable(state)
  end

  def recognized(
        %{
          speech_to_speech_runtime: %{agent_transcription: binding},
          speech_to_speech_capability: %{pid: owner},
          speech_reply: %{ref: ref, owner: owner} = reply
        } = state,
        owner,
        ref,
        text
      )
      when not is_nil(binding) do
    # A streaming recognizer can fail while the LLM is still speaking.
    # A gap is terminal for STT only. Keep the speaker open until playout.
    if is_nil(text) and is_nil(reply.reducer.played) do
      %{state | speech_reply: %{reply | recognition_gap?: true}}
    else
      settle(state, reply, LLMReply.recognized(reply.reducer, ref, text))
    end
  end

  def recognized(state, _, _, _), do: state

  def receipt(%{speech_to_speech_runtime: %{agent_transcription: binding}} = state, _, _, _, _)
      when not is_nil(binding), do: state

  def receipt(
        %{speech_to_speech_capability: %{pid: pid}, speech_reply: %{ref: ref, owner: pid} = reply} =
          state,
        pid,
        ref,
        text,
        ms
      ) do
    status = if reply.interrupted?, do: :interrupted, else: :completed
    settle(state, reply, LLMReply.receipt(reply.reducer, ref, status, text, ms))
  end

  def receipt(state, _, _, _, _), do: state

  def played(
        %{speech_to_speech_capability: %{pid: pid}, speech_reply: %{ref: ref, owner: pid} = reply} =
          state,
        pid,
        ref,
        ms
      ) do
    result = LLMReply.played(reply.reducer, ref, ms)
    no_text? = reply.recognition_gap? or state.speech_to_speech_runtime.agent_transcript_disabled?

    case result do
      {:ok, reducer, :waiting} when no_text? ->
        settle(state, reply, LLMReply.recognized(reducer, ref, nil))

      _ ->
        settle(state, reply, result)
    end
  end

  def played(state, _, _, _), do: state

  def unplayed(
        %{speech_reply: %{ref: ref, owner: pid, command: command, interrupted?: false}} = state,
        pid,
        ref
      )
      when not is_nil(command) do
    state =
      if state.speech_reply.replacement do
        Vxpipe.CallEngine.RoomAuthority.AgentOutput.emit_turn_interrupted(
          command,
          state.speech_reply.replacement,
          0,
          state
        )
      else
        state
      end

    state
    |> interrupted(pid, ref, 0)
    |> recognized(pid, ref, nil)
    |> receipt(pid, ref, "", 0)
  end

  def unplayed(state, _, _), do: state

  def remember_output(
        %{speech_reply: %{ref: ref, owner: pid} = reply} = state,
        pid,
        ref,
        turn,
        ms,
        {:awaiting_receipt, interval}
      ) do
    %{state | speech_reply: %{reply | interrupted_output: {turn, ms, interval}}}
  end

  def remember_output(state, _, _, _, _, _), do: state

  def interrupted(%{speech_reply: %{ref: ref, owner: pid} = reply} = state, pid, ref, ms) do
    case LLMReply.interrupt(reply.reducer, ref) do
      {:ok, reducer, _} ->
        unless reply.replacement do
          _ =
            Coordinator.interrupt(
              state.text_capability.pid,
              [],
              reply.command.participant_id,
              reply.command.connection_id
            )
        end

        played(
          %{state | speech_reply: %{reply | reducer: reducer, interrupted?: true}},
          pid,
          ref,
          ms
        )

      :ignored ->
        played(state, pid, ref, ms)
    end
  end

  def interrupted(state, _, _, _), do: state

  defp settle(state, reply, {:ok, reducer, :waiting}),
    do: %{state | speech_reply: %{reply | reducer: reducer}}

  defp settle(state, reply, {:ok, reducer, {:settle, _, text}}) do
    state = publish_receipt(state, reply, text)
    command = reply.command

    state =
      cond do
        not is_binary(text) -> state
        reply.interrupted? -> OutputHistory.partial(state, command, command.id, text)
        true -> OutputHistory.confirm(state, command, command.id, text)
      end

    _ = OutputHistory.settle(state, command)

    state
    |> TurnState.complete(command)
    |> FirstMessage.complete(command)
    |> advance(reply, reducer)
  end

  defp settle(state, _, :ignored), do: state
  defp settle(state, _, _), do: unavailable(state)

  defp publish_receipt(state, %{interrupted_output: {turn, ms, interval}} = reply, text)
       when is_binary(text) do
    alias Vxpipe.CallEngine.RoomAuthority.SpeechToSpeech.AgentTranscript
    # The interrupted slot has already retired. Reuse its original identity and permissions.
    snapshot = %{state | sts_turns: %{turn.provider_turn => turn}}

    projected =
      AgentTranscript.publish(
        snapshot,
        reply.owner,
        turn.agent_id,
        text,
        reply.ref,
        ms,
        interval,
        turn.source_sequence,
        false
      )

    %{projected | sts_turns: state.sts_turns}
  end

  defp publish_receipt(state, _, _), do: state

  defp advance(state, reply, reducer) do
    next = %__MODULE__{owner: reply.owner, generation: reply.generation, reducer: reducer}
    resume_pending(%{state | speech_reply: %{next | pending: reply.pending}})
  end

  defp release_pending(state, next, []), do: %{state | speech_reply: next}

  defp release_pending(state, next, [{key, turn} | rest]) do
    if authorized?(state, next.owner, turn.evidence) do
      next = %{next | pending: rest}
      dispatch(%{state | speech_reply: next}, next, key, turn)
    else
      release_pending(state, next, rest)
    end
  end

  def authorized?(state, owner, %{source: :human_stt} = evidence),
    do: CallerTranscript.authorized_final?(state, owner, evidence)

  def authorized?(state, owner, %{source: :sts} = evidence),
    do:
      Vxpipe.CallEngine.RoomAuthority.SpeechToSpeech.CallerTurns.authorized_final?(
        state,
        owner,
        evidence
      )

  defp unavailable(state) do
    send(
      self(),
      {:vxpipe_sts_unavailable, state.speech_to_speech_capability.pid, :provider_failed}
    )

    state
  end
end
