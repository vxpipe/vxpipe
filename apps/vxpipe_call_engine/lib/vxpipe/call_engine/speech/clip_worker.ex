defmodule Vxpipe.CallEngine.Speech.ClipWorker do
  @moduledoc "Consumes one finite recognition allocation until its ordered terminal or deadline."
  use GenServer

  alias Vxpipe.CallEngine.Speech.{CapabilityTree, ClipPermit, ClipTranscript, Event, Session}

  @chunk_bytes 4_096
  @backoff_ms 5

  def start_link({job, _, _, _} = args),
    do: GenServer.start_link(__MODULE__, args, name: address(job))

  def recognize(job, token, binding, pcm),
    do: GenServer.cast(address(job), {:recognize, self(), token, binding, pcm})

  def append(job, token, pcm, deadline),
    do: GenServer.cast(address(job), {:append, token, pcm, deadline})

  defp address(job), do: CapabilityTree.address({job, __MODULE__})

  @impl true
  def init({_job, tree, token, deadline}), do: {:ok, {:idle, tree, token, deadline}}

  @impl true
  def handle_cast({:recognize, lifetime, token, binding, pcm}, {:idle, tree, token, deadline}) do
    state = %{
      lifetime: lifetime,
      token: token,
      deadline: deadline,
      descriptor: binding.descriptor,
      permit: binding.permit,
      pcm: pcm,
      open?: binding.streaming? and not is_nil(binding.permit),
      session: nil,
      phase: :starting,
      transcript: %ClipTranscript{}
    }

    {:noreply, state, {:continue, {tree, binding}}}
  end

  def handle_cast({:append, token, pcm, deadline}, %{token: token, open?: true} = state) do
    state = %{
      state
      | pcm: state.pcm <> pcm,
        open?: is_nil(deadline),
        deadline: deadline || state.deadline
    }

    if state.phase == :waiting,
      do: continue(%{state | phase: :sending}),
      else: {:noreply, state}
  end

  def handle_cast(_, state), do: {:noreply, state}

  @impl true
  def handle_continue({tree, binding}, state) do
    {adapter, public} = binding.provider
    scope = CapabilityTree.scope(tree)
    remaining = min(5_000, state.deadline - now())

    with true <- remaining > 0,
         {:ok, session, :starting} <-
           Session.start(scope,
             provider: adapter,
             options: public,
             private: session_private(binding),
             start_timeout: remaining,
             call_timeout: remaining,
             finite_input_deadline: state.deadline,
             clip_permit: binding.permit
           ) do
      {:noreply, %{state | session: session}}
    else
      _ -> complete(state, {:error, :start_failed})
    end
  end

  defp session_private(%{stream_module: module, permit: permit, private: private})
       when not is_nil(module),
       do: Keyword.put(private, :agent_guard, ClipPermit.dispatch_guard(permit))

  defp session_private(binding), do: binding.private

  @impl true
  def handle_info({:vxpipe_speech_closed, session, _}, %{session: session} = state),
    do: complete(state, {:error, :session_failed})

  def handle_info({:vxpipe_speech, %Event{session: session} = event}, %{session: session} = state) do
    cond do
      now() >= state.deadline -> complete(state, {:error, :timeout})
      Session.ack(session, event) == :ok -> consume(event, state)
      true -> complete(state, {:error, :session_failed})
    end
  end

  def handle_info(:submit, %{phase: :sending} = state) do
    if now() < state.deadline, do: submit(state), else: complete(state, {:error, :timeout})
  end

  def handle_info(_, state), do: {:noreply, state}

  defp consume(%Event{kind: :ready}, %{phase: :starting} = state) do
    if Session.describe(state.session) == {:ok, state.descriptor},
      do: continue(%{state | phase: :sending}),
      else: complete(state, {:error, :descriptor_mismatch})
  end

  defp consume(%Event{kind: :recognition_window} = event, state) do
    ClipPermit.window(state.permit, event)
    {:noreply, state}
  end

  defp consume(%Event{kind: :turn_ended, turn_ref: ref, text: text} = event, state) do
    case ClipTranscript.append(state.transcript, ref, text) do
      {:ok, transcript} ->
        if transcript.bytes > state.transcript.bytes do
          ClipPermit.segment(state.permit, event)
        end

        {:noreply, %{state | transcript: transcript}}

      error ->
        complete(state, error)
    end
  end

  defp consume(%Event{kind: :input_finished}, %{phase: :sealed} = state),
    do: complete(state, ClipTranscript.finish(state.transcript))

  defp consume(%Event{kind: :input_finished}, state),
    do: complete(state, {:error, :unexpected_terminal})

  defp consume(_event, state), do: {:noreply, state}

  defp submit(%{pcm: <<>>, open?: true} = state), do: {:noreply, %{state | phase: :waiting}}

  defp submit(%{pcm: <<>>} = state) do
    case Session.finish_input(state.session, state.deadline) do
      :ok -> {:noreply, %{state | phase: :sealed}}
      error -> rejected(state, error)
    end
  end

  defp submit(state) do
    size = min(byte_size(state.pcm), @chunk_bytes)
    <<chunk::binary-size(^size), rest::binary>> = state.pcm

    case Session.push_audio(state.session, chunk) do
      :ok -> continue(%{state | pcm: rest})
      error -> rejected(state, error)
    end
  end

  defp continue(state) do
    send(self(), :submit)
    {:noreply, state}
  end

  defp rejected(state, {:error, :busy}) do
    Process.send_after(self(), :submit, @backoff_ms)
    {:noreply, state}
  end

  defp rejected(state, error), do: complete(state, error)

  defp complete(state, result) do
    send(state.lifetime, {:complete, state.token, result})
    {:noreply, :done}
  end

  defp now, do: System.monotonic_time(:millisecond)

  @impl true
  def format_status(status) do
    status
    |> Map.put(:state, :clip_worker)
    |> Map.put(:message, :redacted)
    |> Map.put(:reason, :redacted)
    |> Map.put(:log, [])
  end
end
