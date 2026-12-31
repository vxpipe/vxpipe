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
  def init(jobs), do: {:ok, jobs}

  @impl true
  def handle_cast({:reserve, _, _, _} = request, jobs), do: admit(request, jobs)

  @impl true
  def handle_info({:retry, request}, jobs), do: admit(request, jobs)

  defp admit({:reserve, owner, ref, deadline} = request, jobs) do
    case ClipJob.reserve(jobs, owner, ref, deadline) do
      {:error, :max_children} ->
        Process.send_after(self(), {:retry, request}, 10)

      result ->
        send(owner, {:vxpipe_sts_clip_reserved, self(), ref, result})
    end

    {:noreply, jobs}
  end
end
