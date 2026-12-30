defmodule Vxpipe.Gateway.TestDialerPeer do
  @moduledoc "Control one negotiated dialer transport for lifecycle integration checks."
  alias Vxpipe.Gateway.Dialer

  def connected(run) do
    [{owner, _}] = Registry.lookup(Dialer.Registry, run.run_id)
    %{admission: admission, peer: peer, connection: connection} = :sys.get_state(owner)
    session = admission.session
    %{transport: root} = :sys.get_state(session.admission_owner)

    %{
      owner: owner,
      session: session.admission_owner,
      root: root,
      peer: peer,
      proof: admission.proof,
      connection: connection,
      buffer: admission.buffer
    }
  end

  def signal(media, event) do
    %{peer_connection: peer} = :sys.get_state(media.peer)
    send(media.peer, {:ex_webrtc, peer, {:connection_state_change, event}})
  end

  def replay(previous, current, event) do
    send(
      current.owner,
      {:dialer_media, previous.proof, previous.peer, previous.connection, event}
    )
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
