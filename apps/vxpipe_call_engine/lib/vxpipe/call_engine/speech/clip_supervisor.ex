defmodule Vxpipe.CallEngine.Speech.ClipSupervisor do
  @moduledoc """
  Keeps the two recognition slots and their admission queue local to an
  agent activation. Restart either without restarting playback or retrying
  a lost clip. A new job always uses the registered supervisor.
  """
  use Supervisor
  alias Vxpipe.CallEngine.Speech.{ClipAdmission, ClipJob}

  def start_link(options),
    do: Supervisor.start_link(__MODULE__, options, name: Keyword.fetch!(options, :name))

  @impl true
  def init(options) do
    jobs = Keyword.fetch!(options, :jobs)
    admission = {ClipAdmission, name: Keyword.fetch!(options, :admission), jobs: jobs}

    Supervisor.init(
      [
        ClipJob.supervisor_spec(jobs),
        Supervisor.child_spec(admission, shutdown: :brutal_kill)
      ],
      strategy: :one_for_one
    )
  end
end
