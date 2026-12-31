defmodule Vxpipe.CallEngine.Speech.ClipLifetime do
  @moduledoc """
  Owns a job's absolute deadline and its only result.

  The consumer can block on an outstanding provider command. This separate
  child performs no provider calls, and its exit retires the whole job.
  """
  use GenServer
  alias Vxpipe.CallEngine.Speech.{CapabilityTree, ClipWorker}

  def start_link({job, _, _, _} = args),
    do: GenServer.start_link(__MODULE__, args, name: address(job))

  # Admission already reserved a job for this owner. A timed call here
  # could report an error after the lifetime had accepted its result.
  def submit(job, binding, pcm, token) do
    GenServer.cast(address(job), {:submit, token, binding, :binary.copy(pcm)})
    {:ok, job}
  end

  def append(job, token, pcm, deadline),
    do: GenServer.cast(address(job), {:append, token, pcm, deadline})

  def cancel(job, token), do: GenServer.cast(address(job), {:cancel, token})

  defp address(job), do: CapabilityTree.address({job, __MODULE__})

  @impl true
  def init({job, owner, token, deadline}) do
    Process.send_after(self(), :expire, deadline, abs: true)
    {:ok, %{job: job, owner: owner, deadline: deadline, token: token, active?: false}}
  end

  @impl true
  def handle_cast({:submit, token, binding, pcm}, %{token: token, active?: false} = state) do
    if now() < state.deadline do
      ClipWorker.recognize(state.job, token, binding, pcm)
      {:noreply, %{state | active?: true}}
    else
      publish(state, {:error, :timeout})
    end
  end

  def handle_cast({:append, token, pcm, deadline}, %{token: token, active?: true} = state) do
    ClipWorker.append(state.job, token, pcm, deadline)

    if deadline do
      Process.send_after(self(), :expire, deadline, abs: true)
      {:noreply, %{state | deadline: min(state.deadline, deadline)}}
    else
      {:noreply, state}
    end
  end

  def handle_cast({:cancel, token}, %{token: token} = state), do: {:stop, :normal, state}
  def handle_cast(_, state), do: {:noreply, state}

  @impl true
  def handle_info({:complete, token, result}, %{token: token, active?: true} = state) do
    publish(state, if(now() < state.deadline, do: result, else: {:error, :timeout}))
  end

  def handle_info(:expire, %{active?: false} = state), do: {:stop, :normal, state}
  def handle_info(:expire, state), do: publish(state, {:error, :timeout})
  def handle_info(_, state), do: {:noreply, state}

  defp publish(state, result) do
    send(state.owner, {:vxpipe_clip, state.job, result})
    {:stop, :normal, state}
  end

  defp now, do: System.monotonic_time(:millisecond)

  @impl true
  def format_status(status) do
    status
    |> Map.put(:state, :clip_lifetime)
    |> Map.put(:message, :redacted)
    |> Map.put(:reason, :redacted)
    |> Map.put(:log, [])
  end
end
