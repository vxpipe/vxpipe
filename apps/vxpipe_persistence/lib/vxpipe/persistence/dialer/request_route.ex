defmodule Vxpipe.Persistence.Dialer.RequestRoute do
  @moduledoc "Private request ownership under the same token, delivery and receipt protocol as published calls."
  import Ecto.Query
  alias Vxpipe.Calls.Dialer.Run
  alias Vxpipe.Persistence.DataDestinationRetirement
  alias Vxpipe.Persistence.Schema.{DataDestination, DataRequest, DialerRun, Tenant}

  @private [log: false, telemetry_event: nil]

  def current(repo, pin, %{draft: %{flow_id: flow, draft_id: revision}} = request) do
    query =
      from([r, _] in pinned(active(), pin),
        where:
          r.run_id == ^request.call_id and r.room_id == ^request.room_id and
            r.incarnation_id == ^request.incarnation_id and r.flow_id == ^flow and
            r.revision == ^revision,
        lock: "FOR SHARE"
      )

    with %DialerRun{} = run <- repo.one(query, @private),
         now = DateTime.utc_now(),
         true <- Run.live?(run, now) and DateTime.before?(now, request.expires_at) do
      deadline = Enum.min([run.lease_until, run.expires_at, request.expires_at], DateTime)
      {%{dialer_run_id: run.run_id}, %{caller_id_number: run.caller_number}, deadline}
    end
  end

  def current(_, _, _), do: nil

  # A pool or row lock can delay the result beyond any one of these cutoffs.
  defmacrop deadline(run, req) do
    quote do
      type(
        fragment(
          "least(?, ?, ?)",
          unquote(run).lease_until,
          unquote(run).expires_at,
          unquote(req).expires_at
        ),
        :utc_datetime_usec
      )
    end
  end

  def fresh?(:ordinary), do: true
  def fresh?(%DateTime{} = until), do: DateTime.before?(DateTime.utc_now(), until)
  def fresh?(_), do: false

  def lookup(repo, digest, id) do
    query =
      from([r, _, d, request] in registered(id),
        where: request.token_digest == ^digest,
        select:
          {{request, r.run_id, r.room_id, d.url, r.tenant_key, r.owner}, deadline(r, request)}
      )

    case repo.one(query, @private) do
      {row, until} -> if fresh?(until), do: row
      nil -> nil
    end
  end

  def deliverable(repo, pin, id, run_id) do
    query =
      from([r, _, _, req] in pinned(registered(id), pin),
        where:
          r.run_id == ^run_id and req.expires_at > ^DateTime.utc_now() and
            is_nil(req.response_digest),
        select: deadline(r, req)
      )

    if fresh?(repo.one(query, @private)), do: :ok, else: {:error, :not_found}
  end

  def receipt_deadline(repo, pin, id) do
    query = from([r, _, _, req] in pinned(registered(id), pin), select: deadline(r, req))
    repo.one(query, @private)
  end

  defp active do
    now = DateTime.utc_now()

    from(r in DialerRun,
      join: t in Tenant,
      on: t.key == r.tenant_key,
      join: d in DataDestination,
      as: :destination,
      on: d.tenant_id == t.id,
      where:
        r.origin == "flow_editor_dialer" and r.state == :active and
          r.lease_until > ^now and r.expires_at > ^now,
      where: ^DataDestinationRetirement.available()
    )
  end

  defp registered(id) do
    from([r, _, d] in active(),
      join: req in DataRequest,
      on:
        req.dialer_run_id == r.run_id and req.incarnation_id == r.incarnation_id and
          req.destination_id == d.id and req.destination_revision == d.revision,
      where: req.id == ^id
    )
  end

  defp pinned(query, pin) do
    from([r, _, d] in query,
      where:
        r.tenant_key == ^pin.tenant and d.id == ^pin.id and
          d.revision == ^pin.revision and d.url == ^pin.url
    )
  end
end
