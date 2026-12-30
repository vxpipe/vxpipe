defmodule Vxpipe.CallEngine.Speech.Input do
  @moduledoc false
  use GenServer

  alias Vxpipe.CallEngine.Speech.{Allocation, CapabilityTree, Channel}

  def start_link({allocation, _} = pair),
    do: GenServer.start_link(__MODULE__, pair, name: address(allocation))

  def address(allocation), do: CapabilityTree.address({allocation.generation, :input})

  def submit(allocation, command, audio),
    do: GenServer.cast(address(allocation), {:input, command, audio})

  # STT admission and dispatch are one channel turn. The worker rechecks
  # cancellation and expiry immediately before invoking the bound provider.
  def dispatch(%{descriptor: %{kind: :stt}} = state, input, audio) do
    next =
      submit_stt(
        state.input_worker,
        state.input_permit,
        state.module,
        state.producer,
        input.command,
        audio
      )

    %{state | input: %{input | claimed?: true}, input_permit: next}
  end

  def dispatch(state, input, audio) do
    submit(state.allocation, input.command, audio)
    %{state | input: input}
  end

  def result_reference(%{descriptor: %{kind: :stt}} = state, _command), do: state.input_permit
  def result_reference(_state, command), do: command.ref

  # One admitted command at a time. Both peers advance to the same fresh
  # reference, so a replay cannot reach the provider or settle a later slot.
  def submit_stt(worker, permit, module, provider, command, audio) do
    next = make_ref()
    GenServer.cast(worker, {:stt, permit, next, module, provider, command, audio})
    next
  end

  @impl true
  def init({allocation, permit}) do
    channel = GenServer.whereis(Channel.address(allocation))
    {:ok, %{allocation: allocation, channel: channel, permit: permit}}
  end

  @impl true
  def handle_cast(
        {:stt, permit, next, module, provider, command, audio},
        %{permit: permit} = state
      ) do
    result = deliver(state.allocation, module, provider, command, audio)
    GenServer.cast(state.channel, {:input_result, next, self(), result})
    {:noreply, %{state | permit: next}}
  end

  def handle_cast({:stt, _, _, _, _, _, _}, state), do: {:noreply, state}

  def handle_cast({:input, command, audio}, state) do
    result = execute(state.allocation, command, audio)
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

  defp execute(allocation, command, audio) do
    remaining = command.deadline - System.monotonic_time(:millisecond)

    with true <- remaining > 0 and Allocation.valid?(allocation),
         {:ok, module, provider} <-
           GenServer.call(Channel.address(allocation), {:claim_input, command.ref}, remaining) do
      deliver(allocation, module, provider, command, audio)
    else
      _failure -> {:error, :session_failed}
    end
  rescue
    _error -> {:error, :session_failed}
  catch
    _kind, _reason -> {:error, :session_failed}
  end

  defp deliver(allocation, module, provider, command, audio) do
    if deliverable?(
         Allocation.valid?(allocation),
         command.deadline,
         System.monotonic_time(:millisecond)
       ),
       do: execute_provider(module, provider, command, audio),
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
