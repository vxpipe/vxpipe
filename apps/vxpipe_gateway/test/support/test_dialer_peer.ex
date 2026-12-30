defmodule Vxpipe.Gateway.TestDialerPeer do
  @moduledoc "Control one negotiated dialer transport for lifecycle integration checks."
  alias Vxpipe.Gateway.Dialer

  def connected(run) do
    [{owner, _}] = Registry.lookup(Dialer.Registry, run.run_id)
    %{admission: %{session: session}, peer: peer} = :sys.get_state(owner)
    %{transport: root} = :sys.get_state(session.admission_owner)
    %{owner: owner, session: session.admission_owner, root: root, peer: peer}
  end

  # Freeze even OTP system messages until the test explicitly restores scheduling.
  def freeze(pid, fun) do
    true = :erlang.suspend_process(pid)

    try do
      fun.()
    after
      :erlang.resume_process(pid)
    end
  end

  def hold(pid, fun) do
    :ok = :sys.suspend(pid)

    try do
      fun.()
    after
      resume(pid)
    end
  end

  defp resume(pid) do
    :sys.resume(pid)
  catch
    :exit, _ -> :ok
  end
end
