defmodule Vxpipe.CallEngine.Speech.ClipAdmission do
  @moduledoc """
  Reserves a supervised recognition job without blocking speech playback.

  Only an owner, deadline and reference travel through this queue. The
  capability must still have permission to supply the audio when the job
  becomes available. A retiring job can briefly hold the last slot.
  """
  use GenServer
  alias Vxpipe.CallEngine.Speech.ClipJob

  def start_link(opts),
    do:
      GenServer.start_link(__MODULE__, Keyword.fetch!(opts, :jobs),
        name: Keyword.fetch!(opts, :name)
      )

  def reserve(server, ref, deadline),
    do: GenServer.cast(server, {:reserve, self(), ref, deadline})

  @impl true
  def init(jobs), do: {:ok, {jobs, :queue.new()}}

  # A newer request must never take a just-released slot ahead of the
  # first waiting reply. Only the head of the queue schedules a retry.
  @impl true
  def handle_cast({:reserve, _, _, _} = request, {jobs, queue}) do
    pending = :queue.in(request, queue)
    if :queue.is_empty(queue), do: admit(jobs, pending), else: {:noreply, {jobs, pending}}
  end

  @impl true
  def handle_info(:retry, {jobs, queue}), do: admit(jobs, queue)

  defp admit(jobs, queue) do
    case :queue.out(queue) do
      {:empty, _} ->
        {:noreply, {jobs, queue}}

      {{:value, {:reserve, owner, ref, deadline}}, rest} ->
        case ClipJob.reserve(jobs, owner, ref, deadline) do
          {:error, :max_children} ->
            Process.send_after(self(), :retry, 10)
            {:noreply, {jobs, queue}}

          result ->
            send(owner, {:vxpipe_sts_clip_reserved, self(), ref, result})
            admit(jobs, rest)
        end
    end
  end
end
