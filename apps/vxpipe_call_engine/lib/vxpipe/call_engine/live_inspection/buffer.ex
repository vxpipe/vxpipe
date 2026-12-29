defmodule Vxpipe.CallEngine.LiveInspection.Buffer do
  @moduledoc false

  use GenServer

  @behaviour Vxpipe.CallEngine.Readiness.Adapter

  alias Vxpipe.CallEngine.Readiness.Resource

  alias Vxpipe.CallEngine.Archive.Fact
  alias Vxpipe.CallEngine.CallVariables.{BaselineSnapshot, UpdateSnapshot}
  alias Vxpipe.CallEngine.LiveInspection.{Port, Snapshot}

  @call_timeout 250

  @impl Vxpipe.CallEngine.Readiness.Adapter
  def readiness(buffer) do
    GenServer.call(buffer, :readiness, @call_timeout)
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  @doc "A caller-owned, unregistered buffer that survives only until its private deadline."
  def dialer(%{origin: :flow_editor_dialer} = plan, owner, expires_at) when is_pid(owner) do
    settings =
      :vxpipe_call_engine
      |> Application.fetch_env!(Vxpipe.CallEngine.Application)
      |> Keyword.fetch!(:live_inspection)

    identity = %{
      tenant_id: plan.tenant_id,
      call_id: plan.call_id,
      room_id: plan.room_id,
      incarnation_id: Vxpipe.CallEngine.Id.generate(:room_incarnation)
    }

    child_spec(Keyword.merge(settings, identity: identity, owner: owner, expires_at: expires_at))
  end

  @doc false
  def claimable?(private, used, live, same), do: private and not used and live and same

  def claim(buffer, plan) when is_pid(buffer) do
    GenServer.call(
      buffer,
      {:claim, Map.take(plan, [:tenant_id, :call_id, :room_id])},
      @call_timeout
    )
  catch
    :exit, _ -> {:error, :private_inspection_required}
  end

  def claim(_, _), do: {:error, :private_inspection_required}

  def private_snapshot(buffer), do: private_read(buffer, :read)
  def seal(buffer), do: private_read(buffer, :seal)

  defp private_read(buffer, operation) do
    GenServer.call(buffer, {:private, operation}, 1_000)
  catch
    :exit, _ -> {:error, :call_not_live}
  end

  def for_plan(%{origin: :flow_editor_dialer}, options) do
    case Keyword.get(options, :dialer_inspection_port) do
      %Port{} = port -> {:ok, port}
      _ -> {:error, :unavailable}
    end
  end

  def for_plan(plan, _options), do: port(plan.tenant_id, plan.call_id)

  def start_link(options) do
    identity = Keyword.fetch!(options, :identity)
    name = unless Keyword.has_key?(options, :owner), do: via(identity.tenant_id, identity.call_id)
    GenServer.start_link(__MODULE__, options, name: name)
  end

  def child_spec(options) do
    identity = Keyword.fetch!(options, :identity)

    %{
      id: {__MODULE__, identity.incarnation_id},
      start: {__MODULE__, :start_link, [options]},
      restart: :temporary
    }
  end

  @spec port(GenServer.server()) :: {:ok, Port.t()} | {:error, :unavailable}
  def port(buffer) do
    case GenServer.call(buffer, :port, @call_timeout) do
      %Port{} = port -> {:ok, port}
      _ -> {:error, :unavailable}
    end
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  @spec port(String.t(), String.t()) :: {:ok, Port.t()} | {:error, :unavailable}
  def port(tenant_id, call_id) do
    case Vxpipe.CallEngine.ProcessNames.entries(registry_key(tenant_id, call_id)) do
      [{buffer, _value}] -> port(buffer)
      [] -> {:error, :unavailable}
    end
  end

  @spec snapshot(String.t(), String.t()) :: {:ok, Snapshot.t()} | {:error, :call_not_live}
  def snapshot(tenant_id, call_id) do
    case Vxpipe.CallEngine.ProcessNames.entries(registry_key(tenant_id, call_id)) do
      [{buffer, _value}] -> {:ok, GenServer.call(buffer, :snapshot, @call_timeout)}
      [] -> {:error, :call_not_live}
    end
  catch
    :exit, _reason -> {:error, :call_not_live}
  end

  @impl true
  def init(options) do
    identity = Keyword.fetch!(options, :identity)
    maximum_pending_records = Keyword.fetch!(options, :maximum_pending_records)
    maximum_retained_records = Keyword.fetch!(options, :maximum_retained_records)
    port = Port.new(self(), maximum_pending_records)
    owner = Keyword.get(options, :owner)
    expires_at = Keyword.get(options, :expires_at)

    monitor =
      if owner do
        Process.send_after(
          self(),
          :expire,
          max(0, DateTime.diff(expires_at, DateTime.utc_now(), :millisecond))
        )

        Process.monitor(owner)
      end

    {:ok,
     %{
       identity: identity,
       owner: owner,
       monitor: monitor,
       expires_at: expires_at,
       claimed: false,
       sealed: nil,
       readiness_resource: Resource.new(:live_inspection, :room, __MODULE__, options),
       port: port,
       maximum_retained_records: maximum_retained_records,
       records: :queue.new(),
       record_count: 0,
       dropped_records: 0,
       latest_fact_sequence: nil,
       latest_variable_revision: nil
     }}
  end

  @impl true
  def handle_call(:readiness, _from, state) do
    status = if Port.open?(state.port), do: :ready, else: :failed
    {:reply, {:ok, state.readiness_resource, status}, state}
  end

  def handle_call({:claim, identity}, _, state) do
    live =
      is_nil(state.sealed) and not is_nil(state.expires_at) and
        DateTime.before?(DateTime.utc_now(), state.expires_at)

    if claimable?(
         is_pid(state.owner),
         state.claimed,
         live,
         identity == Map.delete(state.identity, :incarnation_id)
       ) do
      {:reply, {:ok, state.identity.incarnation_id, state.port, state.expires_at, state.owner},
       %{state | claimed: true}}
    else
      {:reply, {:error, :private_inspection_required}, state}
    end
  end

  def handle_call({:private, operation}, {owner, _}, %{owner: owner} = state) do
    if DateTime.before?(DateTime.utc_now(), state.expires_at) do
      state =
        if operation == :seal and is_nil(state.sealed) do
          Port.close(state.port)
          %{state | sealed: snapshot(state), records: :queue.new()}
        else
          state
        end

      {:reply, {:ok, state.sealed || snapshot(state)}, state}
    else
      {:stop, :normal, {:error, :call_not_live}, state}
    end
  end

  def handle_call(:port, _from, %{owner: nil} = state), do: {:reply, state.port, state}
  def handle_call(:snapshot, _from, %{owner: nil} = state), do: {:reply, snapshot(state), state}
  def handle_call(_, _, state), do: {:reply, {:error, :call_not_live}, state}

  defp snapshot(state) do
    port_stats = Port.stats(state.port)

    %Snapshot{
      tenant_id: state.identity.tenant_id,
      call_id: state.identity.call_id,
      room_id: state.identity.room_id,
      incarnation_id: state.identity.incarnation_id,
      records: Enum.map(:queue.to_list(state.records), &:erlang.binary_to_term(&1, [:safe])),
      latest_fact_sequence: state.latest_fact_sequence,
      latest_variable_revision: state.latest_variable_revision,
      dropped_records: state.dropped_records,
      rejected_records:
        port_stats.rejected + if(Port.open?(state.port), do: 0, else: port_stats.pending)
    }
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _, _}, %{monitor: ref} = state),
    do: {:stop, :normal, state}

  def handle_info(:expire, %{owner: owner} = state) when is_pid(owner),
    do: {:stop, :normal, state}

  def handle_info({:vxpipe_live_inspection, kind, token, record}, state) do
    case Port.message(state.port, {kind, token, record}) do
      {:ok, record} -> {:noreply, accept(record, state)}
      :error -> {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    Port.close(state.port)
    :ok
  end

  defp accept(record, state) do
    if is_nil(state.sealed) and belongs_to_call?(record, state.identity) do
      :ok = Port.acknowledge(state.port)
      if state.owner, do: send(state.owner, {:dialer_changed, self()})
      state |> retain(record) |> advance(record)
    else
      :ok = Port.discard(state.port)
      state
    end
  end

  defp retain(state, record) do
    records = :queue.in(:erlang.term_to_binary(record), state.records)
    count = state.record_count + 1

    if count > state.maximum_retained_records do
      {{:value, _oldest}, records} = :queue.out(records)
      %{state | records: records, dropped_records: state.dropped_records + 1}
    else
      %{state | records: records, record_count: count}
    end
  end

  defp advance(state, %Fact{} = fact) do
    %{state | latest_fact_sequence: max(state.latest_fact_sequence || 0, fact.sequence)}
  end

  defp advance(state, %BaselineSnapshot{} = snapshot) do
    %{
      state
      | latest_variable_revision:
          max(state.latest_variable_revision || 0, snapshot.global_revision)
    }
  end

  defp advance(state, %UpdateSnapshot{} = snapshot) do
    %{
      state
      | latest_variable_revision:
          max(state.latest_variable_revision || 0, snapshot.global_revision)
    }
  end

  defp belongs_to_call?(record, identity) do
    record.tenant_id == identity.tenant_id and record.call_id == identity.call_id and
      record.room_id == identity.room_id and record.incarnation_id == identity.incarnation_id
  end

  defp via(tenant_id, call_id) do
    Vxpipe.CallEngine.ProcessNames.name(registry_key(tenant_id, call_id))
  end

  defp registry_key(tenant_id, call_id), do: {:live_inspection, tenant_id, call_id}
end
