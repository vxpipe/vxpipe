defmodule Vxpipe.CallEngine.Speech.ClipJob do
  @moduledoc """
  A temporary speech scope and consumer for one finite clip.

  Start a bounded job supervisor under the participating agent. The job
  lives independently of the two conversational speech slots. Its scope
  monitors the owner even when the input worker is waiting on a provider.

  The owner must monitor the returned job. A DOWN without an earlier
  result means the job failed or was cancelled. A result can arrive just
  before teardown. Wait for DOWN before requesting a new slot. If admission
  still reports max_children, retry only within the new clip's deadline.
  """
  use Supervisor

  alias Vxpipe.CallEngine.Speech.{CapabilityTree, ClipLifetime, ClipRecognition, ClipWorker}

  @maximum_duration_seconds 30
  @maximum_bytes 2_880_000
  @maximum_job_ms 5_000

  def supervisor_spec(name \\ nil, slots \\ 2) do
    Supervisor.child_spec(
      {DynamicSupervisor, name: name, strategy: :one_for_one, max_children: slots},
      id: __MODULE__
    )
  end

  def start(supervisor, %ClipRecognition{streaming?: false} = binding, pcm, deadline)
      when is_binary(pcm) and is_integer(deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)
    rate = binding.descriptor.format.sample_rate

    if allowed?(byte_size(pcm), rate, remaining) do
      launch(supervisor, binding, pcm, deadline)
    else
      {:error, :invalid_clip}
    end
  end

  def start(_, _, _, _), do: {:error, :invalid_clip}

  @doc false
  def allowed?(bytes, rate, remaining) do
    bytes > 0 and bytes <= @maximum_bytes and rem(bytes, 2) == 0 and
      bytes <= rate * 2 * @maximum_duration_seconds and
      within_budget?(remaining)
  end

  @doc false
  def within_budget?(remaining), do: remaining > 0 and remaining <= @maximum_job_ms

  # Reserve a slot with only the owner and deadline. A delayed or rejected
  # request never leaves credentials or audio in the supervisor's mailbox.
  defp launch(supervisor, binding, pcm, deadline) do
    token = make_ref()

    case reserve(supervisor, self(), token, deadline) do
      {:ok, job} -> ClipLifetime.submit(job, binding, pcm, token)
      error -> error
    end
  end

  @doc false
  def reserve(supervisor, owner, token, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining in 1..35_000 do
      spec = {__MODULE__, {owner, deadline, token}}

      case bounded(
             fn -> DynamicSupervisor.start_child(supervisor, spec) end,
             min(remaining, @maximum_job_ms)
           ) do
        :ignore -> {:error, :timeout}
        result -> result
      end
    else
      {:error, :timeout}
    end
  end

  def cancel(supervisor, job),
    do: bounded(fn -> DynamicSupervisor.terminate_child(supervisor, job) end, 1_000)

  defp bounded(action, timeout) do
    task =
      Task.async(fn ->
        try do
          action.()
        catch
          :exit, _ -> {:error, :unavailable}
        end
      end)

    case Task.yield(task, timeout) do
      {:ok, result} ->
        result

      nil ->
        Task.shutdown(task, :brutal_kill)
        {:error, :timeout}
    end
  end

  def start_link({_, deadline, _} = args) do
    if System.monotonic_time(:millisecond) < deadline,
      do: Supervisor.start_link(__MODULE__, args),
      else: :ignore
  end

  def child_spec(args) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [args]},
      restart: :temporary,
      type: :supervisor,
      # Cancelling one stalled job must not tie up the shared supervisor
      # indefinitely. Its linked scope and owner monitors also retire on exit.
      shutdown: 500
    }
  end

  @impl true
  def init({owner, deadline, token}) do
    name = CapabilityTree.address({self(), :clip_scope})

    children = [
      Supervisor.child_spec({CapabilityTree, owner: owner, name: name}, significant: true),
      Supervisor.child_spec({ClipWorker, {self(), name, token, deadline}},
        restart: :temporary,
        significant: true,
        shutdown: :brutal_kill
      ),
      Supervisor.child_spec({ClipLifetime, {self(), owner, token, deadline}},
        restart: :temporary,
        significant: true,
        shutdown: :brutal_kill
      )
    ]

    Supervisor.init(children, strategy: :one_for_all, auto_shutdown: :any_significant)
  end
end
