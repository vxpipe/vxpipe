defmodule Vxpipe.CallEngine.DialerLifetime do
  @moduledoc """
  A significant room child keeps the editor deadline and lifetime of the
  admitted owner and meter independent of the inspection feed and database.
  The ordinary flow duration still runs in CallLifecycle.
  """

  use GenServer, restart: :temporary

  alias Vxpipe.CallEngine.ProcessNames
  @graceful_stop_ms 1_000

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

  def start_link({key, owner, meter, expiry}) do
    GenServer.start_link(__MODULE__, {owner, meter, expiry}, name: ProcessNames.name(key))
  end

  def retire(tenant, room, incarnation) do
    key = {:dialer_lifetime, tenant, room, incarnation}
    GenServer.call(ProcessNames.name(key), :retire, 1_000)
  catch
    :exit, _ -> {:error, :room_unavailable}
  end

  @impl true
  def init({owner, meter, expiry}) do
    remaining = max(0, DateTime.diff(expiry, DateTime.utc_now(), :millisecond))
    Process.send_after(self(), :retire, remaining)
    {:ok, %{owner: owner, owner_ref: Process.monitor(owner), meter_ref: Process.monitor(meter)}}
  end

  @impl true
  def handle_call(:retire, {owner, _}, %{owner: owner} = state) do
    # The normal hangup gets a bounded opportunity to finish usage and
    # transfers. A blocked authority cannot hold this tree indefinitely.
    Process.send_after(self(), :retire, @graceful_stop_ms)
    {:reply, :ok, state}
  end

  def handle_call(:retire, _, state), do: {:reply, {:error, :room_unavailable}, state}

  @impl true
  def handle_info(:retire, state), do: {:stop, :normal, state}

  def handle_info({:DOWN, ref, :process, _, _}, state)
      when ref == state.owner_ref or ref == state.meter_ref,
      do: {:stop, :normal, state}
end
