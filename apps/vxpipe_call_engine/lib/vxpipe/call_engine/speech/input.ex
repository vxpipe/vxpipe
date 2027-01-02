defmodule Vxpipe.CallEngine.Speech.Input do
  @moduledoc false
  use GenServer

  alias Vxpipe.CallEngine.Speech.{
    Allocation,
    CapabilityTree,
    Channel,
    ClipPermit,
    DirectInput,
    EventQueue,
    FiniteInput,
    STSInput
  }

  def start_link({allocation, _, _} = init),
    do: GenServer.start_link(__MODULE__, init, name: address(allocation))

  def address(allocation), do: CapabilityTree.address({allocation.generation, :input})

  # Admission runs in the channel before dispatch to either receiver.
  def admit(state, allocation, caller, command) do
    cond do
      allocation != state.allocation or caller != state.consumer -> {:error, :not_owner}
      not Allocation.valid?(allocation) or state.producer_down? -> {:error, :closed}
      not state.active? -> {:error, :not_ready}
      not supported?(state, command) -> {:error, :unsupported_operation}
      command.deadline <= System.monotonic_time(:millisecond) -> {:error, :command_timeout}
      not is_nil(state.input) -> {:error, :busy}
      state.finish in [:sealed, :complete] -> FiniteInput.repeated(command)
      true -> reserve(state, command)
    end
  end

  # The API can lose its channel while blocked in a call. Record the kind
  # of admission on the existing ticket, without another round trip.
  @admitted 1
  @stream 3
  defp reserve(state, command) do
    stream? =
      streaming_stt?(state.descriptor.kind, state.allocation.finite_input_deadline, state.clip?) and
        Map.get(command, :operation) != :finish_input

    ticket = if stream?, do: @stream, else: @admitted

    with :ok <- FiniteInput.admission(state.finish, command, EventQueue.idle?(state.events)),
         :ok <- :atomics.compare_exchange(command.token, 1, 0, ticket),
         {:ok, contexts} <-
           STSInput.stage_context(
             state.descriptor,
             state.module,
             command,
             state.response_contexts
           ) do
      {:ok, contexts, stream?}
    else
      {:error, _} = error -> error
      _claimed -> {:error, :command_timeout}
    end
  end

  def streaming_stt?(kind, deadline, clip?), do: kind == :stt and is_nil(deadline) and not clip?

  def interrupted(allocation, command, cause) do
    stream? = :atomics.get(command.token, 1) == @stream
    interruption(stream?, Allocation.status(allocation), cause)
  end

  @doc false
  def interruption(true, :closed, _), do: {:error, :closed}
  def interruption(true, _, _), do: {:error, :session_failed}
  def interruption(false, _, :timeout), do: {:error, :session_failed}
  def interruption(false, :live, _), do: {:error, :session_failed}
  def interruption(false, _, _), do: {:error, :closed}

  defp supported?(state, %{operation: :finish_input}) do
    state.descriptor.kind == :stt and state.descriptor.finite_input? and
      function_exported?(state.module, :finish_input, 1)
  end

  defp supported?(%{finish: phase}, %{operation: {:input_activity, _}}) when phase != :raw,
    do: false

  defp supported?(state, command), do: STSInput.supported?(state.descriptor, command)

  def submit(allocation, command, audio),
    do: GenServer.cast(address(allocation), {:input, command, audio})

  # Finite and non-streaming commands require an explicit worker claim.
  def dispatch(state, %{claimed?: false} = input, audio) do
    submit(state.allocation, input.command, audio)
    %{state | input: input}
  end

  def dispatch(%{direct_permit: permit} = state, %{command: command} = input, audio)
      when is_reference(permit) and not is_map_key(command, :operation),
      do: DirectInput.submit(state, input, {:audio, audio})

  def dispatch(
        %{direct_permit: permit} = state,
        %{command: %{operation: {:stt_frame, frame}}} = input,
        _audio
      )
      when is_reference(permit),
      do: DirectInput.submit(state, input, {:frame, frame})

  def dispatch(state, input, audio) do
    next =
      submit_stt(
        state.input_worker,
        state.input_permit,
        state.module,
        state.producer,
        input.command,
        audio
      )

    input = Map.put(input, :stream, {state.input_worker, next})
    %{state | input: input, input_permit: next}
  end

  def expected_result(_state, %{stream: target}), do: target
  def expected_result(%{input_worker: worker}, %{command: %{ref: ref}}), do: {worker, ref}

  # One admitted command at a time. Both peers advance to the same fresh
  # reference, so a replay cannot reach the provider or settle a later slot.
  def submit_stt(worker, permit, module, provider, command, audio) do
    next = make_ref()
    GenServer.cast(worker, {:stt, permit, next, module, provider, command, audio})
    next
  end

  @impl true
  def init({allocation, permit, clip_permit}) do
    if clip_permit, do: ClipPermit.attach(clip_permit)
    channel = GenServer.whereis(Channel.address(allocation))
    {:ok, %{allocation: allocation, channel: channel, permit: permit, clip_permit: clip_permit}}
  end

  @impl true
  def handle_cast(
        {:stt, permit, next, module, provider, command, audio},
        %{permit: permit, clip_permit: nil} = state
      ) do
    result = deliver(state.allocation, module, provider, command, audio, nil)
    GenServer.cast(state.channel, {:input_result, next, self(), result})
    {:noreply, %{state | permit: next}}
  end

  def handle_cast({:stt, _, _, _, _, _, _}, state), do: {:noreply, state}

  def handle_cast({:input, command, audio}, state) do
    result = execute(state, command, audio)
    GenServer.cast(state.channel, {:input_result, command.ref, self(), result})
    {:noreply, state}
  end

  @impl true
  def format_status(status) do
    status
    |> Map.put(:state, :speech_input)
    |> Map.put(:message, :redacted)
    |> Map.put(:reason, :redacted)
    |> Map.put(:log, [])
  end

  defp execute(%{allocation: allocation, clip_permit: permit}, command, audio) do
    remaining = command.deadline - System.monotonic_time(:millisecond)

    with true <- remaining > 0 and Allocation.valid?(allocation),
         {:ok, module, provider} <-
           GenServer.call(Channel.address(allocation), {:claim_input, command.ref}, remaining) do
      if is_nil(permit) or ClipPermit.allowed?(permit, command.deadline) do
        deliver(allocation, module, provider, command, audio, permit)
      else
        {:error, :session_failed}
      end
    else
      _failure -> {:error, :session_failed}
    end
  rescue
    _error -> {:error, :session_failed}
  catch
    _kind, _reason -> {:error, :session_failed}
  end

  defp deliver(allocation, module, provider, command, audio, permit) do
    if deliverable?(
         Allocation.valid?(allocation),
         command.deadline,
         System.monotonic_time(:millisecond)
       ),
       do: authorized(permit, module, provider, command, audio),
       else: {:error, :session_failed}
  rescue
    _error -> {:error, :session_failed}
  catch
    _kind, _reason -> {:error, :session_failed}
  end

  @doc false
  def deliverable?(valid?, deadline, now), do: valid? and now < deadline

  defp accepted(:ok), do: :ok
  defp accepted({:error, :busy}), do: {:error, :busy}
  defp accepted(_failure), do: {:error, :session_failed}

  defp authorized(nil, module, provider, command, audio),
    do: execute_provider(module, provider, command, audio)

  defp authorized(permit, module, provider, command, audio),
    do:
      ClipPermit.deliver(permit, audio, fn ->
        execute_provider(module, provider, command, audio)
      end)

  defp execute_provider(module, provider, %{operation: :finish_input}, _audio),
    do: accepted(module.finish_input(provider))

  defp execute_provider(module, provider, %{operation: {:stt_frame, frame}}, _audio),
    do: accepted(module.push_frame(provider, frame))

  defp execute_provider(module, provider, %{response_context: context} = command, payload) do
    operation =
      case Map.get(command, :operation) do
        {:push_text, reference, text} -> {:text, reference, text}
        {:platform_event, _, _} = event -> event
        {:begin_opening, reference, opening} -> {:opening, reference, opening}
        {:input_activity, boundary} -> {:activity, boundary}
        {:llm_reply, _} = command -> command
        {:tool_result, call, result} -> {:tool_result, call, result}
        nil -> {:audio, payload}
      end

    case module.submit_input(provider, context, operation) do
      :ok ->
        :ok

      {:error, reason}
      when reason in [:busy, :unsupported_operation, :stale_request, :invalid_tool_result] ->
        {:error, reason}

      _failure ->
        {:error, :session_failed}
    end
  end

  defp execute_provider(
         module,
         provider,
         %{operation: {operation, reference, input}},
         _payload
       )
       when operation in [:begin_opening, :platform_event] do
    if function_exported?(module, operation, 3) do
      case apply(module, operation, [provider, reference, input]) do
        :ok -> :ok
        {:error, reason} when reason in [:busy, :unsupported_operation] -> {:error, reason}
        _failure -> {:error, :session_failed}
      end
    else
      {:error, :unsupported_operation}
    end
  end

  defp execute_provider(module, provider, %{operation: {:push_text, reference, text}}, _payload) do
    case module.push_text(provider, reference, text) do
      :ok ->
        :ok

      {:error, reason} when reason in [:busy, :unsupported_operation] ->
        {:error, reason}

      _failure ->
        {:error, :session_failed}
    end
  end

  defp execute_provider(module, provider, %{operation: {:input_activity, boundary}}, _payload) do
    case module.input_activity(provider, boundary) do
      :ok ->
        :ok

      {:error, reason} when reason in [:busy, :unsupported_operation] ->
        {:error, reason}

      _failure ->
        {:error, :session_failed}
    end
  end

  defp execute_provider(module, provider, %{operation: {:tool_result, call, result}}, _payload) do
    case module.send_tool_result(provider, call, result) do
      :ok ->
        :ok

      {:error, reason} when reason in [:busy, :unsupported_operation, :stale_request] ->
        {:error, reason}

      _failure ->
        {:error, :session_failed}
    end
  end

  defp execute_provider(module, provider, %{operation: {:speak, reference}}, text) do
    case module.speak(provider, reference, text) do
      :ok ->
        :ok

      {:error, reason}
      when reason in [
             :busy,
             :empty_text,
             :invalid_text,
             :input_too_large,
             :output_too_large,
             :unsupported_character
           ] ->
        {:error, reason}

      _failure ->
        {:error, :session_failed}
    end
  end

  defp execute_provider(module, provider, %{operation: {:cancel, reference}}, playback) do
    case module.cancel(provider, reference, playback) do
      :ok -> :ok
      _failure -> {:error, :session_failed}
    end
  end

  defp execute_provider(module, provider, _command, audio),
    do: accepted(module.push_audio(provider, audio))
end
