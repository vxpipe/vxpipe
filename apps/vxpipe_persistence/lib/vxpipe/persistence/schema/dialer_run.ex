defmodule Vxpipe.Persistence.Schema.DialerRun do
  @moduledoc false
  use Ecto.Schema
  alias Vxpipe.Calls.Dialer.{Draft, Run}

  @primary_key {:id, Ecto.UUID, autogenerate: true}
  @derive {Inspect, only: [:state, :reason, :expires_at]}
  schema "flow_dialer_runs" do
    field(:origin, :string, default: "flow_editor_dialer")
    field(:tenant_key, :string)
    field(:user_id, Ecto.UUID)
    field(:session_id, Ecto.UUID, redact: true)
    field(:editor_digest, :binary, redact: true)
    field(:review_replaced, :boolean, default: false)
    field(:media_confirmed, :boolean, default: false)
    field(:flow_id, :string)
    field(:revision, :integer)
    field(:source_digest, :string)
    field(:binding_digest, :binary)
    field(:max_duration_ms, :integer)
    field(:caller_number, :string)
    field(:state, Ecto.Enum, values: [:prepared, :starting, :active, :stopping, :ended])
    field(:prepared_until, :utc_datetime_usec)
    field(:expires_at, :utc_datetime_usec)
    field(:created_at, :utc_datetime_usec)
    field(:lease_until, :utc_datetime_usec)
    field(:ended_at, :utc_datetime_usec)
    field(:reason, Ecto.Enum, values: Run.reasons())
    field(:owner, :string)
    field(:run_id, Ecto.UUID)
    field(:room_id, :string)
    field(:incarnation_id, :string)
  end

  def project(%__MODULE__{} = row) do
    fields = Map.from_struct(row)
    struct(Run, Map.put(fields, :draft, struct(Draft, fields)))
  end
end
