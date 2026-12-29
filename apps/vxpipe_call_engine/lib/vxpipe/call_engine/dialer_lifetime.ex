defmodule Vxpipe.CallEngine.DialerLifetime do
  @moduledoc """
  A significant room child keeps the editor deadline and lifetime of the
  admitted owner and meter independent of the inspection feed and database.
  The ordinary flow duration still runs in CallLifecycle.
  """

  # A child start can have waited in the dynamic supervisor. A gated room
  # can also wait between opening and releasing its participants.
  def check(%{origin: :flow_editor_dialer}, options) do
    {meter, expiry} = Keyword.fetch!(options, :dialer_usage)
    owner = Keyword.fetch!(options, :dialer_owner)
    if available?(owner, meter, expiry), do: :ok, else: {:error, :private_run_ended}
  end

  def check(_, _), do: :ok

  def available?(owner, meter, expiry) do
    admitted?(
      Process.alive?(owner),
      Process.alive?(meter),
      DateTime.before?(DateTime.utc_now(), expiry)
    )
  end

  @doc false
  def admitted?(owned, metered, unexpired), do: owned and metered and unexpired

  def child_spec({owner, meter, expiry}) do
    watch = fn ->
      owner_ref = Process.monitor(owner)
      meter_ref = Process.monitor(meter)
      remaining = max(0, DateTime.diff(expiry, DateTime.utc_now(), :millisecond))

      receive do
        {:DOWN, ref, :process, _, _} when ref in [owner_ref, meter_ref] -> :ok
      after
        remaining -> :ok
      end
    end

    Supervisor.child_spec({Task, watch}, id: __MODULE__, restart: :temporary, significant: true)
  end
end
